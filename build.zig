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
const binding = @import("bindings/zig/build.zig");
const tests = @import("src/build/tests.zig");
const capi = @import("src/build/capi.zig");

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

// A model precedes its core. Move its entry to packets when the lab can walk real code. A
// model whose core landed without a lab sets `mutants`: its integration checks catch its bugs.
// A model without a Lean proof clears `lean`, so `proofs` plants no bugs for it.
const models = [_]struct { name: []const u8, dir: []const u8, mutants: bool = false, lean: bool = true }{
    .{ .name = "execution", .dir = "specs/core/001-execution" },
    .{ .name = "volume", .dir = "specs/core/002-volume" },
    .{ .name = "files", .dir = "specs/core/003-files" },
    .{ .name = "handoff", .dir = "specs/core/004-handoff" },
    .{ .name = "store", .dir = "specs/core/005-store" },
    .{ .name = "abi", .dir = "specs/core/006-host-abi", .lean = false },
    .{ .name = "durability", .dir = "specs/core/009-durability", .mutants = true, .lean = false },
    .{ .name = "budget", .dir = "specs/core/011-budget", .mutants = true, .lean = false },
    .{ .name = "capi", .dir = "specs/python/001-c-api", .mutants = true, .lean = false },
};

const packets = [_]Packet{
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
    // The lab asks the owner generation and receipt decisions at every edge and state.
    .{ .name = "takeover", .dir = "specs/core/007-takeover", .labs = &.{
        .{ .config = "takeover-lab", .args = &.{} },
    }, .module = "src/files/takeover.zig" },
    // The lab asks a live mount worker's journal decision at every request edge.
    .{ .name = "mounts", .dir = "specs/core/008-mounts", .labs = &.{
        .{ .config = "mounts", .args = &.{} },
    }, .module = "src/files/live.zig" },
};

const Images = struct { stored: *std.Build.Module, compressed: *std.Build.Module, files: *std.Build.Step.WriteFile };

/// The tools that record a selection's images: `jsimage` builds the realm and `jsencode` codes
/// the compressed image from the stored one.
const ImageTools = struct { record: *std.Build.Step.Compile, encode: *std.Build.Step.Compile };

/// The files `jsimage` and `jsencode` record for a selection: both encodings, the prelude, the
/// engine sum and the deferred scripts.
const realm_files = [_][]const u8{ "realm.img", "realm.stored", "prelude.lz", "engine.sum", "scripts.lz" };

const Library = enum { esnext, web, node };

/// The libraries an image holds. Intl and Temporal combine with each library.
// `formatter` binds the native Intl formatter to a custom image that records `native.js`
// without the rest of the Intl library.
const Selection = struct { lib: Library, intl: bool = false, formatter: bool = false };

// The Intl and Temporal realm initializers, recorded before the library and custom scripts.
// `native.js` replaces the polyfill's NumberFormat, PluralRules, Locale and canonicalization, and
// adds Collator, with the engine's formatter (`src/intl`), so it runs after the polyfill.
const intl_scripts = [_][]const u8{ "src/lib/intl/runtime.js", "src/lib/intl/native.js", "src/lib/intl/warm.js" };

/// The Intl formatter a cell binds when its image holds `native.js`. Lazy analysis keeps it
/// out of every build whose image does not.
fn intlModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/intl/intl.zig"), .target = target, .optimize = optimize });
}

/// A module whose `all` lists every locale file (`src/intl/data/<tag>.zint`) by tag, for the
/// SDK tests that supply them as a host does.
fn localeFiles(b: *std.Build) std.Build.LazyPath {
    const tags = @import("src/intl/tags.zig").all;
    const files = b.addWriteFiles();
    var source: std.ArrayList(u8) = .empty;
    source.appendSlice(b.allocator, "pub const all = .{\n") catch @panic("OOM");
    for (tags) |tag| {
        _ = files.addCopyFile(b.path(b.fmt("src/intl/data/{s}.zint", .{tag})), b.fmt("{s}.zint", .{tag}));
        source.appendSlice(b.allocator, b.fmt("    .{{ \"{s}\", @embedFile(\"{s}.zint\") }},\n", .{ tag, tag })) catch @panic("OOM");
    }
    source.appendSlice(b.allocator, "};\n") catch @panic("OOM");
    return files.add("locales.zig", source.items);
}

/// Whether a setup script is the native Intl surface, so a custom image binds the formatter.
fn nativeIntl(scripts: []const std.Build.LazyPath) bool {
    for (scripts) |s| {
        const path = switch (s) {
            .src_path => |p| p.sub_path,
            .cwd_relative => |p| p,
            else => continue,
        };
        if (std.mem.endsWith(u8, path, "lib/intl/native.js")) return true;
    }
    return false;
}

// Keep library internals in one lexical scope, separate from custom setup scripts.
fn imageScripts(b: *std.Build, selection: Selection, custom: []const std.Build.LazyPath) []const std.Build.LazyPath {
    const lib = selection.lib;
    const intl: []const std.Build.LazyPath = if (selection.intl) &.{ b.path(intl_scripts[0]), b.path(intl_scripts[1]), b.path(intl_scripts[2]) } else &.{};
    if (lib == .esnext) return std.mem.concat(b.allocator, std.Build.LazyPath, &.{ intl, custom }) catch @panic("OOM");
    const web = .{ "bind", "utf8", "console", "random", "noble/crypto", "idna/data", "web", "bytes" };
    const node = .{
        "buffer",  "host",   "events", "process",     "path",           "fs",     "util",            "assert", "child-process",
        "crypto",  "module", "os",     "querystring", "string-decoder", "timers", "timers-promises", "url",    "zlib",
        "globals",
    };
    var parts: std.ArrayList([]const u8) = .empty;
    parts.append(b.allocator, "(() => { 'use strict';") catch @panic("OOM");
    parts.append(b.allocator, @embedFile("src/lib/wasm/load.js")) catch @panic("OOM");
    inline for (web ++ node, 0..) |file, i| {
        if (i < web.len or lib == .node) {
            parts.append(b.allocator, @embedFile("src/lib/" ++ file ++ ".js")) catch @panic("OOM");
        }
    }
    parts.append(b.allocator, "})();") catch @panic("OOM");
    const source = std.mem.join(b.allocator, "\n", parts.items) catch @panic("OOM");
    const decoder = "// Deferred initializer.\n" ++
        "Object.defineProperty(globalThis, 'WebAssembly', { writable: true, configurable: true, value: (function(WebAssembly) {\n" ++
        @embedFile("src/lib/wasm/runtime.js") ++ "\n})({}) });";
    const library = [_]std.Build.LazyPath{
        b.addWriteFiles().add("decoder.js", decoder),
        b.addWriteFiles().add("library.js", source),
    };
    return std.mem.concat(b.allocator, std.Build.LazyPath, &.{ intl, &library, custom }) catch @panic("OOM");
}

fn buildImages(b: *std.Build, tools: ImageTools, scripts: []const std.Build.LazyPath, contract: []const u8, selection: Selection) Images {
    const run = b.addRunArtifact(tools.record);
    const stored = run.addOutputFileArg("realm.stored");
    run.addFileArg(b.path("src/cell/prelude.js"));
    const prelude = run.addOutputFileArg("prelude.lz");
    const engine = run.addOutputFileArg("engine.sum");
    const deferred = run.addOutputFileArg("scripts.lz");
    if (scripts.len != 0 or contract.len != 0) {
        run.addArg(contract);
        for (scripts) |script| run.addFileArg(script);
    }
    const encode = b.addRunArtifact(tools.encode);
    encode.addFileArg(stored);
    // Native cells link only the stored image, so they never wait for the compressed one.
    const stored_files = b.addWriteFiles();
    const files = b.addWriteFiles();
    for ([_]*std.Build.Step.WriteFile{ stored_files, files }) |dir| {
        _ = dir.addCopyFile(stored, "realm.stored");
        _ = dir.addCopyFile(engine, "engine.sum");
        _ = dir.addCopyFile(deferred, "scripts.lz");
    }
    _ = files.addCopyFile(encode.addOutputFileArg("realm.img"), "realm.img");
    _ = files.addCopyFile(prelude, "prelude.lz");
    return imageModules(b, stored_files, files, selection);
}

/// The images under `dir/<lib>[-intl]`, which `zig build realm` installed with the same flags.
/// Release jobs record each image once and share it across targets, since recording Intl takes
/// a minute of a core build.
fn prebuiltImages(b: *std.Build, dir: []const u8, selection: Selection) Images {
    const files = b.addWriteFiles();
    const name = b.fmt("{t}{s}", .{ selection.lib, if (selection.intl) "-intl" else "" });
    for (realm_files) |file| _ = files.addCopyFile(.{ .cwd_relative = b.pathJoin(&.{ dir, name, file }) }, file);
    return imageModules(b, files, files, selection);
}

fn imageModules(b: *std.Build, stored_files: *std.Build.Step.WriteFile, files: *std.Build.Step.WriteFile, selection: Selection) Images {
    // Linux maps the stored heap copy-on-write at a whole-page offset. Wasm downloads
    // only the compressed template and expands it once per instance.
    const deferred = b.fmt("pub const scripts = @embedFile(\"scripts.lz\");\n" ++
        "pub const lib: u32 = {d};\npub const intl = {};\npub const formatter = {};\n" ++
        "pub const engine = @import(\"std\").mem.readInt(u64, @embedFile(\"engine.sum\")[0..8], .little);\n", .{ @backingInt(selection.lib), selection.intl, selection.intl or selection.formatter });
    const stored = b.fmt("{s}const data align(16 << 10) = @embedFile(\"realm.stored\").*;\n" ++
        "pub const bytes: []const u8 = &data;\n", .{deferred});
    const compressed = b.fmt("{s}pub const bytes = @embedFile(\"realm.img\");\n" ++
        "pub const source = @embedFile(\"prelude.lz\");\n", .{deferred});
    return .{
        .stored = b.createModule(.{ .root_source_file = stored_files.add("stored.zig", stored) }),
        .compressed = b.createModule(.{ .root_source_file = files.add("image.zig", compressed) }),
        .files = files,
    };
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The module `sdk` over a prebuilt C library, which builds none of the engine below.
    if (b.option(bool, "binding", "Make `sdk` the binding over the C library, not the engine (default off)") orelse false) {
        _ = binding.add(b, "bindings/zig/", binding.arguments(b, target, optimize));
        return;
    }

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
    const jsimage = devTool(b, "jsimage", "tools/jsimage.zig", &.{ .{ .name = "js", .module = js_host }, .{ .name = "intl", .module = intlModule(b, b.graph.host, .Debug) } });
    // The encoder reaches little of the engine, so ReleaseSafe compiles quickly and searches fast.
    const image_tools: ImageTools = .{ .record = jsimage, .encode = hostTool(b, "jsencode", "tools/jsencode.zig", &.{.{ .name = "js", .module = js_host }}) };
    const lib = b.option(Library, "lib", "Cell library (default: esnext)") orelse .esnext;
    const intl = b.option(bool, "intl", "Add Intl and Temporal to the cell library (default off)") orelse false;
    const selection: Selection = .{ .lib = lib, .intl = intl };
    const setup_scripts = b.option([]const std.Build.LazyPath, "image-script", "Trusted setup scripts in execution order") orelse &.{};
    const scripts = imageScripts(b, selection, setup_scripts);
    const contract = b.option([]const u8, "image-contract", "Host operation contract for snapshot compatibility") orelse "";
    const realm_dir = b.option([]const u8, "realm", "Link the images `zig build realm` installed under this directory");
    const bound: Selection = .{ .lib = lib, .intl = intl, .formatter = nativeIntl(setup_scripts) };
    const images = if (realm_dir) |dir| prebuiltImages(b, dir, bound) else buildImages(b, image_tools, scripts, contract, bound);
    const realm_step = b.step("realm", "Install this selection's recorded images for -Drealm");
    realm_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = images.files.getDirectory(),
        .install_dir = .prefix,
        .install_subdir = b.fmt("realm/{t}{s}", .{ lib, if (intl) "-intl" else "" }),
    }).step);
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
            .{ .name = "intl", .module = intlModule(b, target, optimize) },
        },
    });
    const volume = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig") });
    const shell = shellModule(b, volume);
    // The codes every SDK shares, generated from src/abi/contract.zon.
    const abi_module = b.createModule(.{ .root_source_file = b.path("src/abi/abi.zig") });
    const sdk = b.addModule("sdk", .{
        .root_source_file = b.path("src/sdk/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend", .module = cell },
            .{ .name = "abi", .module = abi_module },
            .{ .name = "files", .module = volume },
            .{ .name = "shell", .module = shell },
            .{ .name = "python", .module = pythonImport(b, false) },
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
    const pack = hostTool(b, "pack", "tools/pack.zig", &.{.{ .name = "js", .module = js_host }});
    const custom = scripts.len != 0;
    const cell_wasm = cellWasm(b, wasm_opt, wasm_backend, pack, .plain, custom, selection);
    const typed_wasm = cellWasm(b, wasm_opt, wasm_backend, pack, .typed, custom, selection);
    const latency = b.addSystemCommand(&.{ "node", "--no-warnings" });
    latency.addFileArg(b.path("bench/compilation.mjs"));
    latency.addFileArg(cellWasm(b, wasm_opt, wasm_backend, pack, .timed, custom, selection));
    latency.has_side_effects = true;
    b.step("type-latency", "Measure type erasure inside the Wasm compiler").dependOn(&latency.step);
    const typed_step = b.step("wasm-ts", "Build the cell with both JavaScript and TypeScript");
    typed_step.dependOn(&b.addInstallBinFile(typed_wasm, "zembed-cell-ts.wasm").step);
    b.addNamedLazyPath("zembed-cell-ts.wasm", typed_wasm);
    const wasm_step = b.step("wasm", "Build zembed-cell.wasm for JavaScript hosts");
    wasm_step.dependOn(&b.addInstallBinFile(cell_wasm, "zembed-cell.wasm").step);
    // A consumer installs the module under its own name: `dependency.namedLazyPath("zembed-cell.wasm")`.
    b.addNamedLazyPath("zembed-cell.wasm", cell_wasm);

    // A package that depends on zembed configures only the modules and artifacts above, as
    // ZLS does, so it never reads the tables below or builds the oracle.
    if (!b.isRoot()) return;

    // The TypeScript package stages the core modules below, from one graph.
    const ts_wasm = b.step("ts-wasm", "Build every Wasm module the TypeScript package stages");
    const prebuilt = b.option([]const u8, "core-wasm", "Stage core modules from this directory");
    const intl_budget = b.step("budget-intl", "Check the Intl and Temporal core module against bench/budgets.zon");
    // The default core module, its shell variant, its Intl variant and its Python variant,
    // which `budget` checks.
    var core_wasm_paths: [4]?std.Build.LazyPath = .{ null, null, null, null };
    if (lib != .esnext or intl or custom or contract.len != 0) {
        const fail = &b.addFail("ts-wasm builds the default library: drop -Dlib, -Dintl, -Dimage-script and -Dimage-contract").step;
        ts_wasm.dependOn(fail);
        intl_budget.dependOn(fail);
    }

    const with_sqlite = b.option(bool, "sqlite", "Link the SQLite store adapter") orelse false;

    // The runtime core's C ABI (src/abi/exports.zig, include/zembed.h), which the Rust and Swift
    // SDKs link.
    // Bare Wasm decompresses its image at start instead of linking the larger stored form.
    const extra = b.option(Interpreters, "core-interpreters", "Link none, sh or py (both) beside JavaScript in the static library") orelse .py;
    const core_lib = coreLibrary(b, target, optimize, if (bare_wasm) realm_image else realm_stored, abi_module, with_sqlite, extra != .none, extra == .py, false, capi.extensionDir(b));
    const core_step = b.step("core", "Build the runtime core's static C library and header");
    core_step.dependOn(&b.addInstallArtifact(core_lib, .{}).step);
    core_step.dependOn(&b.addInstallFile(b.path("include/zembed.h"), "include/zembed.h").step);

    // The Swift SDK's static library for each Apple target, installed as
    // `zig-out/swift/<target>/libzembedcore.a`. On a Mac the step also packs them with the header
    // into `zig-out/swift/Zembed.xcframework`, which `bindings/swift` links.
    const swift_step = b.step("swift", "Build the Swift SDK's static libraries and xcframework");
    const swift_headers = b.addWriteFiles();
    // Headers sit under the module's own directory, so SwiftPM copies them beside another static
    // xcframework's headers instead of over its `include/module.modulemap`.
    _ = swift_headers.addCopyFile(b.path("include/zembed.h"), "CZembed/zembed.h");
    _ = swift_headers.add("CZembed/module.modulemap", "module CZembed {\n  header \"zembed.h\"\n  link \"zembedcore\"\n  link \"sqlite3\"\n  export *\n}\n");
    // xcodebuild refuses an existing output, which a restored cache can hold when the step reruns.
    const swift_xcframework = b.addSystemCommand(&.{ "/bin/sh", "-c", "out=$1; shift; rm -rf \"$out\"; exec xcodebuild -create-xcframework \"$@\" -output \"$out\"", "xcframework" });
    const xcframework_dir = swift_xcframework.addOutputDirectoryArg("Zembed.xcframework");
    // An xcframework holds one library per platform, so both macOS architectures share one.
    const swift_macos = b.addSystemCommand(&.{ "lipo", "-create", "-output" });
    const swift_macos_lib = swift_macos.addOutputFileArg("libzembedcore.a");
    var swift_macos_count: u32 = 0;
    // Verify tests Debug libraries for the targets each job runs. Release builds each library
    // ReleaseSafe in its own job with `-Dswift-target`, then packs them with `-Dswift-libs`.
    const swift_optimize = b.option(std.builtin.OptimizeMode, "swift-optimize", "Mode of the Swift SDK's libraries (default safe)") orelse .safe;
    const swift_only = b.option([]const u8, "swift-target", "Build or pack only these comma-separated Swift libraries, such as macos-arm64,ios-arm64");
    const swift_libs = b.option([]const u8, "swift-libs", "Pack DIR/<target>/libzembedcore.a instead of building the Swift libraries");
    // The xcframework links the image `-Dlib` selects, as Cargo features select Rust's. Its
    // default esnext image keeps snapshots and images compatible with the other default SDKs.
    for (swift_targets) |entry| {
        if (swift_only) |only| {
            var names = std.mem.tokenizeScalar(u8, only, ',');
            const picked = while (names.next()) |name| {
                if (std.mem.eql(u8, name, entry.name)) break true;
            } else false;
            if (!picked) continue;
        }
        const swift_lib: std.Build.LazyPath = if (swift_libs) |dir|
            .{ .cwd_relative = b.fmt("{s}/{s}/libzembedcore.a", .{ dir, entry.name }) }
        else built: {
            // Apple platforms ship libsqlite3, which the modulemap links, so Swift opens SQLite stores.
            const core = coreLibrary(b, b.resolveTargetQuery(entry.query), swift_optimize, realm_stored, abi_module, true, true, true, false, capi.extensionDir(b));
            const install = b.addInstallArtifact(core, .{ .dest_dir = .{ .override = .{ .custom = b.fmt("swift/{s}", .{entry.name}) } } });
            swift_step.dependOn(&install.step);
            break :built core.getEmittedBin();
        };
        if (entry.query.os_tag == .macos) {
            swift_macos.addFileArg(swift_lib);
            swift_macos_count += 1;
            continue;
        }
        swift_xcframework.addArg("-library");
        swift_xcframework.addFileArg(swift_lib);
        swift_xcframework.addArg("-headers");
        swift_xcframework.addDirectoryArg(swift_headers.getDirectory());
    }
    if (swift_macos_count > 0) {
        swift_xcframework.addArg("-library");
        swift_xcframework.addFileArg(swift_macos_lib);
        swift_xcframework.addArg("-headers");
        swift_xcframework.addDirectoryArg(swift_headers.getDirectory());
    }
    if (b.graph.host.result.os.tag == .macos) swift_step.dependOn(&b.addInstallDirectory(.{
        .source_dir = xcframework_dir,
        .install_dir = .{ .custom = "swift" },
        .install_subdir = "Zembed.xcframework",
    }).step);

    // The runtime core for JavaScript hosts: the C ABI as a freestanding wasm reactor, one
    // module per library, Intl choice and interpreter choice, each through `wasm-opt -Oz`. The
    // `-py` module carries the shell and Python. The TypeScript SDK loads only the module a
    // runtime's options select.
    {
        const wasm_core_target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = .freestanding,
            .cpu_features_add = std.Target.wasm.featureSet(&.{.simd128}),
        });
        const core_wasm_step = b.step("core-wasm", "Build the runtime core's modules for JavaScript hosts");
        ts_wasm.dependOn(core_wasm_step);
        // CI builds each library's modules in its own job, and the SDK jobs stage them.
        const only = b.option(Library, "core-lib", "Build only this library's core modules");
        const only_intl = b.option(bool, "core-intl", "Build only the core modules with or without Intl");
        for ([_]Selection{
            .{ .lib = .esnext },
            .{ .lib = .web },
            .{ .lib = .node },
            .{ .lib = .esnext, .intl = true },
            .{ .lib = .web, .intl = true },
            .{ .lib = .node, .intl = true },
        }) |other| {
            if (only) |kept| if (other.lib != kept) continue;
            if (only_intl) |kept| if (other.intl != kept) continue;
            const other_images = if (other.lib == selection.lib and other.intl == selection.intl)
                images
            else
                buildImages(b, image_tools, imageScripts(b, other, &.{}), "", other);
            for ([_]Interpreters{ .none, .sh, .py }) |interpreters| {
                const with_shell = interpreters != .none;
                const with_python = interpreters == .py;
                const name = b.fmt("zembed-core{s}{s}{s}", .{
                    if (other.lib == .esnext) "" else b.fmt("-{t}", .{other.lib}),
                    if (other.intl) "-intl" else "",
                    switch (interpreters) {
                        .none => "",
                        .sh => "-sh",
                        .py => "-py",
                    },
                });
                const file = b.fmt("{s}.wasm", .{name});
                const output = if (prebuilt) |dir|
                    std.Build.LazyPath{ .cwd_relative = b.pathJoin(&.{ dir, file }) }
                else
                    coreWasm(b, wasm_core_target, wasm_opt, pack, other_images.compressed, abi_module, name, with_shell, with_python, capi.extensionDir(b));
                core_wasm_step.dependOn(&b.addInstallFileWithDir(output, .{ .custom = "core-wasm" }, file).step);
                if (other.lib == .esnext and !other.intl) core_wasm_paths[
                    switch (interpreters) {
                        .none => 0,
                        .sh => 1,
                        .py => 3,
                    }
                ] = output;
                if (other.lib == .esnext and other.intl and !with_shell) core_wasm_paths[2] = output;
            }
        }

        // The C API bridge end to end on the wasm core: the Python core module with the test
        // extension of tests/python/capi/ext, through the TypeScript SDK's sources, against
        // the cases CPython 3.15 recorded.
        const ext = b.root.joinString(b.allocator, "tests/python/capi/ext") catch @panic("out of memory");
        const capi_core = coreWasm(b, wasm_core_target, wasm_opt, pack, images.compressed, abi_module, "zembed-core-py", true, true, ext);
        const capi_ts = b.addSystemCommand(&.{ "node", "--no-warnings", "--import" });
        capi_ts.addFileArg(b.path("bindings/ts/scripts/resolve.ts"));
        capi_ts.addFileArg(b.path("bindings/ts/test/capi.ts"));
        capi_ts.addFileArg(capi_core);
        capi_ts.addDirectoryArg(b.path("tests/python/capi/cases"));
        capi_ts.addDirectoryArg(b.path("bindings/ts/src"));
        capi_ts.expectExitCode(0);
        b.step("test:ts:capi", "The C API bridge on the wasm core through the TypeScript SDK").dependOn(&capi_ts.step);
        b.step("capi-wasm", "Build the Python core module with the C API test extension").dependOn(&b.addInstallFileWithDir(capi_core, .{ .custom = "capi-wasm" }, "zembed-core-py.wasm").step);
    }
    const check = b.step("check", "Compile everything, run nothing");
    // The examples and simulation already compile their own programs in CI.
    const tools = b.step("check-tools", "Compile the cell, test262 runner and labs");
    check.dependOn(tools);
    tools.dependOn(&zembed_cell.step);
    tools.dependOn(&core_lib.step);
    const hosts = b.step("test-hosts", "Check migration, wasm fleets and typed cells");
    const native_tests = b.step("test-native", "Run corpora, module graphs and benchmark smoke tests");
    const corpora = b.step("test-corpora", "Run module graphs and the fuzz corpora");
    const benchmarks = b.step("test-benchmarks", "Run benchmark smoke tests and the Linux fleet");
    native_tests.dependOn(corpora);
    native_tests.dependOn(benchmarks);

    const sdk_parity = b.addExecutable(.{
        .name = "sdk-parity",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sdk/parity.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "sdk", .module = sdk }},
        }),
    });
    b.step("sdk-parity", "Install the Zig SDK transcript host").dependOn(
        &b.addInstallArtifact(sdk_parity, .{}).step,
    );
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
    corpora.dependOn(&b.addRunArtifact(store_fuzz).step);

    // A host of the core's C ABI whose backend answers before it reports `Pending`.
    const abi_host = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/sdk/abi.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    }) });
    abi_host.root_module.linkLibrary(core_lib);
    const test_abi = b.step("test-abi", "Drive the core's C ABI as an SDK in another language does");
    test_abi.dependOn(&b.addRunArtifact(abi_host).step);
    // The core as a shared object under a host program that is smaller than its realm image's
    // offset, so a realm mapped from the program's file would fault.
    const shared_core = b.addLibrary(.{
        .name = "zembedshared",
        .linkage = .dynamic,
        .use_llvm = true,
        .use_lld = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sdk/shared_core.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    shared_core.root_module.linkLibrary(core_lib);
    const shared_host = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/sdk/shared.zig"),
        .target = target,
        .optimize = .small,
        .strip = true,
        .link_libc = true,
    }) });
    shared_host.root_module.linkLibrary(shared_core);
    const run_shared = b.addRunArtifact(shared_host);
    if (target.result.os.tag == .linux) test_abi.dependOn(&run_shared.step);

    // The C API bridge end to end through the native core's C ABI: a core library with the
    // test extension of tests/python/capi/ext, against the cases CPython 3.15 recorded. The
    // runtime's C++ half unwinds through the host's unwinder, so the host links libc++.
    {
        const ext = b.root.joinString(b.allocator, "tests/python/capi/ext") catch @panic("out of memory");
        const capi_core = coreLibrary(b, b.graph.host, .Debug, realm_stored, abi_module, false, true, true, false, ext);
        const capi_host = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sdk/capi_core.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .link_libc = true,
            .link_libcpp = true,
        }) });
        capi_host.root_module.linkLibrary(capi_core);
        capi_host.root_module.addAnonymousImport("capi_cases", .{ .root_source_file = b.path("tests/python/capi/cases.zig") });
        b.step("test:zig:capi-core", "The C API bridge through the native core's C ABI on the test extension").dependOn(&b.addRunArtifact(capi_host).step);
    }

    // The C half of Blood's C API bridge (blood/pyext/c), the C sources it shares with the bridge
    // in Zig, the C runtime and the extensions of -Dpy-ext, as one archive that Blood links.
    // blood/tools/pyext/apply.sh runs it with the C half among the directories of -Dpy-ext.
    if (capi.extensionDir(b)) |dir| {
        const archive = b.addLibrary(.{ .name = "pyext", .root_module = b.createModule(.{ .target = target, .optimize = optimize, .pic = true }) });
        capi.linkDir(b, archive.root_module, dir);
        archive.bundle_compiler_rt = false;
        const step_pyext = b.step("blood-pyext", "Build the C half of Blood's C API bridge with the extensions of -Dpy-ext");
        step_pyext.dependOn(&b.addInstallArtifact(archive, .{}).step);
        // On wasm the runtime is a library of its own, whose members a link takes as it needs them.
        for (archive.root_module.link_objects.items) |item| switch (item) {
            .other_step => |runtime| {
                runtime.bundle_compiler_rt = true;
                step_pyext.dependOn(&b.addInstallArtifact(runtime, .{}).step);
            },
            else => {},
        };
    }

    // numpy's and pandas' own tests on a native core with the extensions of -Dpy-ext, scored
    // against the tests CPython 3.15 passes (tools/pyext.zig, tests/python/ext).
    {
        const step = b.step("test:python:ext", "Score numpy's and pandas' tests on a core built with -Dpy-ext");
        const site = b.option([]const u8, "pyext-site", "The pure-Python packages numpy and pandas import");
        const trees = b.option([]const u8, "pyext-tests", "The upstream numpy and pandas trees, with their tests");
        const ext = capi.extensionDir(b);
        if (ext != null and site != null and trees != null) {
            // The runner takes `-Dcpu`, since Nightly builds it on one machine and runs it on
            // others whose CPUs may lack the builder's instructions.
            const ext_core = coreLibrary(b, target, .ReleaseSafe, realm_stored, abi_module, false, true, true, false, ext);
            const exe = b.addExecutable(.{ .name = "pyext", .root_module = b.createModule(.{
                .root_source_file = b.path("tools/pyext.zig"),
                .target = target,
                .optimize = .ReleaseSafe,
                .link_libc = true,
                .link_libcpp = true,
            }) });
            exe.root_module.linkLibrary(ext_core);
            const run = b.addRunArtifact(exe);
            run.setCwd(b.path("."));
            run.has_side_effects = true;
            run.addArgs(&.{ "tests/python/ext", site.?, trees.? });
            if (b.option(bool, "pyext-update", "Rewrite the numpy and pandas expected failures and score") orelse false) run.addArg("--update");
            if (b.option([]const u8, "pyext-only", "Run the test modules whose path starts with one of the comma-separated PREFIXES")) |prefix| run.addArgs(&.{ "--only", prefix });
            if (b.option([]const u8, "pyext-shard", "Run one shard of the test modules: K/N")) |shard| run.addArgs(&.{ "--shard", shard });
            step.dependOn(&run.step);
            b.step("pyext", "Build the numpy and pandas test runner").dependOn(&b.addInstallArtifact(exe, .{}).step);
        } else step.dependOn(&b.addFail("test:python:ext needs -Dpy-ext, -Dpyext-site and -Dpyext-tests").step);
    }

    const checkpoint_fuzz = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/sdk/checkpoint_fuzz.zig"),
        .target = target,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "sdk", .module = sdk }},
    }) });
    b.step("fuzz-checkpoint", "Fuzz manual cell recovery").dependOn(&b.addRunArtifact(checkpoint_fuzz).step);
    corpora.dependOn(&b.addRunArtifact(checkpoint_fuzz).step);

    // Each release's committed checkpoints, which this build resumes or refuses by the reason
    // their header names (specs/core/010-versioning).
    const checkpoints = b.addExecutable(.{ .name = "checkpoints", .root_module = b.createModule(.{
        .root_source_file = b.path("tests/checkpoints/check.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "sdk", .module = sdk }},
    }) });
    const thaw = parallel(b.addRunArtifact(checkpoints));
    thaw.setCwd(b.path("."));
    thaw.addArg("tests/checkpoints");
    if (b.option(bool, "checkpoints-write", "Write this build's checkpoint fixtures for its spec version") orelse false)
        thaw.addArg("--write");
    b.step("checkpoints", "Resume or refuse each release's committed checkpoints").dependOn(&thaw.step);
    corpora.dependOn(&thaw.step);

    const file_bench = b.addExecutable(.{ .name = "bench-files", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/files.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "sdk", .module = sdk }},
    }) });
    b.step("bench-files", "Measure the private volume through the Zig SDK").dependOn(
        &b.addRunArtifact(file_bench).step,
    );

    const replay_bench = b.addExecutable(.{ .name = "bench-replay", .root_module = b.createModule(.{
        .root_source_file = b.path("bench/replay.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "sdk", .module = sdk }},
    }) });
    b.step("bench-replay", "Time shell and Python replays from their answers").dependOn(
        &b.addRunArtifact(replay_bench).step,
    );

    // Each program in examples/, built against the public modules and run.
    const examples = b.step("examples", "Build and run each example");
    // Verify splits the examples across two jobs, each under 5 minutes.
    const examples_shard = parseShard(b.option([]const u8, "examples-shard", "Run only examples I, I+N, and so on, as I/N (default 0/1)") orelse "0/1");
    for ([_][]const u8{ "evaluate", "cell", "sdk", "os", "files", "hello", "store", "inputs", "images", "locales", "network", "deterministic", "loop", "checkpoint", "upgrade", "replay", "declarations", "shell", "inspect", "python", "shipping", "live", "pandas", "persist", "budget", "search", "tools", "hands", "checkout" }, 0..) |name, index| {
        const exe = b.addExecutable(.{ .name = b.fmt("example-{s}", .{name}), .root_module = b.createModule(.{ .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})), .target = target, .optimize = optimize, .imports = &.{ .{ .name = "zembed", .module = zembed }, .{ .name = "cell", .module = cell }, .{ .name = "sdk", .module = sdk } } }) });
        check.dependOn(&exe.step);
        if (index % examples_shard.count != examples_shard.index) continue;
        examples.dependOn(&parallel(b.addRunArtifact(exe)).step);
    }

    // The Zig SDK suite on the default image and on Node with Intl, which adds Web and Node
    // files. The engine builds ReleaseSafe for speed. The SDK stays Debug for line coverage.
    var suites: [2]*std.Build.Step.Compile = undefined;
    const sdk_filter = b.option([]const u8, "sdk-filter", "Zig SDK tests whose name holds this text");
    for ([_]Selection{ .{ .lib = .esnext }, .{ .lib = .node, .intl = true } }, &suites) |image, *suite| {
        const suite_images = buildImages(b, image_tools, imageScripts(b, image, &.{}), "", image);
        const engine = jsCellModule(b, target, .ReleaseSafe, suite_images.stored);
        const files = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig"), .target = target, .optimize = .ReleaseSafe });
        const library = b.createModule(.{
            .root_source_file = b.path("src/sdk/root.zig"),
            .target = target,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "backend", .module = engine },
                .{ .name = "abi", .module = abiModule(b) },
                .{ .name = "files", .module = files },
                .{ .name = "shell", .module = shellModule(b, files) },
                .{ .name = "python", .module = pythonModule(b, target, .ReleaseSafe) },
            },
        });
        const suite_options = b.addOptions();
        suite_options.addOption(bool, "node", image.lib == .node);
        suite_options.addOption(bool, "intl", image.intl);
        suite.* = b.addTest(.{
            .name = b.fmt("sdk-{t}", .{image.lib}),
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/sdk/root.test.zig"),
                .target = target,
                .optimize = .Debug,
                .link_libc = true,
                .imports = &.{.{ .name = "sdk", .module = library }},
            }),
            .filters = if (sdk_filter) |text| &.{text} else &.{},
        });
        // kcov reads the line tables that LLVM writes, not those of the self-hosted backend.
        suite.*.use_llvm = true;
        suite.*.root_module.addOptions("config", suite_options);
        // The locale test adds German to a setup image from the script `build.mjs` writes.
        suite.*.root_module.addAnonymousImport("intl_de", .{
            .root_source_file = b.path("src/lib/intl/locales/de.js"),
        });
        // The Intl parity cases and the cases whose text departs from Node's (tests/intl).
        suite.*.root_module.addAnonymousImport("intl_parity", .{ .root_source_file = b.path("tests/intl/parity.jsonl") });
        suite.*.root_module.addAnonymousImport("intl_departures", .{ .root_source_file = b.path("tests/intl/departures.txt") });
        // Every locale file, as a host supplies them (`intl_locales.all`, by tag).
        suite.*.root_module.addAnonymousImport("intl_locales", .{ .root_source_file = localeFiles(b) });
        suite.*.root_module.linkSystemLibrary("sqlite3", .{});
        check.dependOn(&suite.*.step);
    }
    // Every Intl parity case, which the Node suite samples, for Nightly.
    const parity_all = b.addTest(.{
        .name = "sdk-node-intl-parity",
        .root_module = suites[1].root_module,
        .filters = &.{"as Node does"},
    });
    parity_all.use_llvm = true;
    const parity_run = b.addRunArtifact(parity_all);
    parity_run.setEnvironmentVariable("ZEMBED_INTL_PARITY_ALL", "1");
    parity_run.has_side_effects = true;
    b.step("test:zig:intl-parity", "Run every Intl parity case on the Node image").dependOn(&parity_run.step);
    var coverage: tests.Coverage = .{ .suites = &suites };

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
        _ = reject.addOutputFileArg("realm.stored");
        reject.addFileArg(b.path("src/cell/prelude.js"));
        _ = reject.addOutputFileArg("prelude.lz");
        _ = reject.addOutputFileArg("engine.sum");
        _ = reject.addOutputFileArg("scripts.lz");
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
    const setup = [_]std.Build.LazyPath{
        b.path("examples/settle.js"),
        b.path("examples/image.js"),
        invalid.add("wide.js", wide.items),
    };
    const ledger = buildImages(b, image_tools, &setup, "ledger-1", .{ .lib = .esnext });
    const changed = buildImages(b, image_tools, &setup, "ledger-2", .{ .lib = .esnext });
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
    // The default runtime on the same image, whose loader replaces the esnext realm's.
    {
        const backend = jsCellModule(b, b.graph.host, .ReleaseSafe, ledger.stored);
        const files = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig"), .target = b.graph.host, .optimize = .ReleaseSafe });
        const ledger_sdk = b.createModule(.{
            .root_source_file = b.path("src/sdk/root.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{
                .{ .name = "backend", .module = backend },
                .{ .name = "abi", .module = abiModule(b) },
                .{ .name = "files", .module = files },
                .{ .name = "shell", .module = shellModule(b, files) },
                .{ .name = "python", .module = pythonNone(b) },
            },
        });
        image_test.addArtifactArg(b.addExecutable(.{
            .name = "image-sdk",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/migration/image_sdk.zig"),
                .target = b.graph.host,
                .optimize = .ReleaseSafe,
                .imports = &.{.{ .name = "sdk", .module = ledger_sdk }},
            }),
        }));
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
        unicode_run.addArgs(&.{ ucd, "src/unicode.bin", "src/mappings.bin", "src/python/ucd.bin" });
        b.step("unicode", "Write src/unicode.bin from the UCD files in -Ducd=DIR").dependOn(&unicode_run.step);
    } else b.step("unicode", "Write src/unicode.bin from the UCD files in -Ducd=DIR").dependOn(&b.addFail("the unicode step needs -Ducd=DIR").step);

    // Run test262 over djs's active set, against tests/test262/zembed-failures.txt, and ES module graphs
    // against their recorded output (tools/jsmod.zig). Both load modules through the engine's
    // linker, which their roots turn on with `zembed_modules`.
    {
        const t262_exe = hostTool(b, "test262", "tools/test262.zig", &.{ .{ .name = "js", .module = host_js }, .{ .name = "cell", .module = host_cell } });
        t262_exe.root_module.link_libc = true;
        coverage.test262 = tests.javascript(b, t262_exe);
        tools.dependOn(&t262_exe.step);

        const jsmod_exe = hostTool(b, "jsmod", "tools/jsmod.zig", &.{ .{ .name = "js", .module = host_js }, .{ .name = "cell", .module = host_cell } });
        jsmod_exe.root_module.link_libc = true;
        const jsmod_run = parallel(b.addRunArtifact(jsmod_exe));
        jsmod_run.setCwd(b.path("."));
        jsmod_run.addArg("tests/js/modules.txt");
        if (b.option([]const u8, "jsmod-case", "Run one jsmod case by name")) |name| jsmod_run.addArgs(&.{ "--only", name });
        b.step("jsmod", "Run ES module graphs on the engine against their recorded output").dependOn(&jsmod_run.step);
        coverage.jsmod = jsmod_exe;
        corpora.dependOn(&jsmod_run.step);
    }

    // Run the shell conformance corpus (tests/shell) against its bash 5.3 goldens, and check
    // the outcome against tests/shell/expected-failures.txt (tools/shellspec.zig).
    {
        const shell_volume = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig") });
        const spec_exe = hostTool(b, "shellspec", "tools/shellspec.zig", &.{
            .{ .name = "shell", .module = shellModule(b, shell_volume) },
            .{ .name = "files", .module = shell_volume },
        });
        spec_exe.root_module.link_libc = true;
        // The coverage job merges this report with the Debug SDK traces by line. A ReleaseSafe
        // build drops a third of the shell's lines, which the merge then counts as missed.
        const kcov_help = "Run shell conformance workers under kcov";
        const shell_kcov = b.option(bool, "shell-kcov", kcov_help) orelse false;
        if (shell_kcov) {
            spec_exe.root_module.optimize = .Debug;
            spec_exe.use_llvm = true;
        }
        tools.dependOn(&spec_exe.step);
        const spec_run = b.addRunArtifact(spec_exe);
        spec_run.setCwd(b.path("."));
        spec_run.has_side_effects = true;
        spec_run.addArgs(&.{ "tests/shell", "tests/shell/expected-failures.txt" });
        if (b.option(bool, "shell-update", "Rewrite the shell expected failures and score") orelse false) spec_run.addArg("--update");
        if (b.option([]const u8, "shell-only", "Run the shell cases whose id starts with PREFIX")) |prefix| spec_run.addArgs(&.{ "--only", prefix });
        if (b.option([]const u8, "shell-jobs", "Shell conformance workers (default 2)")) |jobs| spec_run.addArgs(&.{ "--jobs", jobs });
        // CI runs each suite's workers under kcov and uploads the report for the coverage job.
        var spec_report: ?*std.Build.Step = null;
        if (shell_kcov) {
            spec_run.addArg("--kcov");
            spec_report = &b.addInstallDirectory(.{
                .source_dir = spec_run.addOutputDirectoryArg("shell-kcov").path(b, "all"),
                .install_dir = .prefix,
                .install_subdir = "coverage/shell",
            }).step;
        }
        const conformance = b.step("test:shell:conformance", "Run the shell cases against bash 5.3 goldens");
        conformance.dependOn(spec_report orelse &spec_run.step);
        const case_run = b.addRunArtifact(spec_exe);
        case_run.setCwd(b.path("."));
        case_run.has_side_effects = true;
        case_run.addArgs(&.{ "--case", "tests/shell" });
        case_run.addArg(b.option([]const u8, "shell-case", "One shell case id for shell-case") orelse "oils/smoke/0");
        b.step("shell-case", "Show one shell case: -Dshell-case=ID").dependOn(&case_run.step);
        // Seeded cases for differential runs against bash (tests/shell/README.md).
        const gen_run = b.addRunArtifact(devTool(b, "shellgen", "tools/shellgen.zig", &.{}));
        gen_run.addPassthruArgs();
        b.step("shellgen", "Write seeded shell cases: zig build shellgen -- script SEED COUNT").dependOn(&gen_run.step);
    }

    // Run the Python conformance corpus (tests/python) against its CPython 3.14 goldens, and
    // check the outcome against tests/python/expected-failures.txt (tools/pyspec.zig).
    {
        // The coverage job merges this report with the Debug SDK traces by line, so a kcov run
        // builds Python Debug with LLVM line tables, as the shell corpus does.
        const py_kcov = b.option(bool, "python-kcov", "Run Python conformance workers under kcov") orelse false;
        const spec_exe = hostTool(b, "pyspec", "tools/pyspec.zig", &.{
            .{ .name = "python", .module = pythonModule(b, b.graph.host, if (py_kcov) .Debug else .ReleaseSafe) },
        });
        spec_exe.root_module.link_libc = true;
        if (py_kcov) {
            spec_exe.root_module.optimize = .Debug;
            spec_exe.use_llvm = true;
        }
        tools.dependOn(&spec_exe.step);
        const spec_run = b.addRunArtifact(spec_exe);
        spec_run.setCwd(b.path("."));
        spec_run.has_side_effects = true;
        spec_run.addArg("tests/python");
        if (b.option(bool, "python-update", "Rewrite the Python expected failures and score") orelse false) spec_run.addArg("--update");
        if (b.option([]const u8, "python-only", "Run the Python cases whose id starts with PREFIX")) |prefix| spec_run.addArgs(&.{ "--only", prefix });
        if (b.option([]const u8, "python-jobs", "Python conformance workers (default 2)")) |jobs| spec_run.addArgs(&.{ "--jobs", jobs });
        if (b.option([]const u8, "python-shard", "Run one shard of the Python cases: K/N")) |shard| spec_run.addArgs(&.{ "--shard", shard });
        var py_report: ?*std.Build.Step = null;
        if (py_kcov) {
            spec_run.addArg("--kcov");
            py_report = &b.addInstallDirectory(.{
                .source_dir = spec_run.addOutputDirectoryArg("python-kcov").path(b, "all"),
                .install_dir = .prefix,
                .install_subdir = "coverage/python",
            }).step;
        }
        b.step("test:python:conformance", "Run the Python cases against CPython 3.14 goldens").dependOn(py_report orelse &spec_run.step);
        const case_run = b.addRunArtifact(spec_exe);
        case_run.setCwd(b.path("."));
        case_run.has_side_effects = true;
        case_run.addArgs(&.{ "--case", "tests/python" });
        case_run.addArg(b.option([]const u8, "python-case", "One Python case id for python-case") orelse "basics/0prelim.py");
        b.step("python-case", "Show one Python case: -Dpython-case=ID").dependOn(&case_run.step);
        // CPython's regression tests from RustPython's Lib, scored against RustPython's passes.
        const regr_exe = hostTool(b, "pyregr", "tools/pyregr.zig", &.{
            .{ .name = "python", .module = pythonModule(b, b.graph.host, .ReleaseSafe) },
        });
        regr_exe.root_module.link_libc = true;
        tools.dependOn(&regr_exe.step);
        const regr_run = b.addRunArtifact(regr_exe);
        regr_run.setCwd(b.path("."));
        regr_run.has_side_effects = true;
        regr_run.addArg("tests/python/regrtest");
        regr_run.addArg(b.option([]const u8, "pyregr-lib", "RustPython's Lib at the oracle.lock pin") orelse "vendor/rustpython/Lib");
        if (b.option(bool, "pyregr-update", "Rewrite the regrtest expected failures and score") orelse false) regr_run.addArg("--update");
        if (b.option([]const u8, "pyregr-only", "Run the regrtest modules whose name starts with one of the comma-separated PREFIXES")) |prefix| regr_run.addArgs(&.{ "--only", prefix });
        if (b.option([]const u8, "pyregr-shard", "Run one shard of the regrtest modules: K/N")) |shard| regr_run.addArgs(&.{ "--shard", shard });
        if (b.option([]const u8, "pyregr-jobs", "Regrtest workers (default 2)")) |jobs| regr_run.addArgs(&.{ "--jobs", jobs });
        if (b.option([]const u8, "pyregr-engine", "Run the regrtest modules on the machine of this program, such as blood/apps/conform")) |engine| regr_run.addArgs(&.{ "--engine", engine });
        if (b.option([]const u8, "pyregr-out", "Keep each regrtest module's lines in this directory")) |dir| regr_run.addArgs(&.{ "--out", dir });
        b.step("test:python:regrtest", "Run CPython's tests against RustPython's passes").dependOn(&regr_run.step);
    }

    // The snapshot reader reads bytes from outside the process, so it is fuzzed past the
    // checksum (src/snapshot_fuzz.zig). `test` runs its corpus once, and an input reads and
    // collects a whole realm, about 100 ms under the fuzzer's coverage, so the search has its own
    // step: zig build fuzz-snapshot --fuzz=N.
    const snapshot_fuzz = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/snapshot_fuzz.zig"), .target = target, .optimize = .ReleaseSafe }) });
    b.step("fuzz-snapshot", "Fuzz the snapshot reader past its checksum: zig build fuzz-snapshot --fuzz[=N]").dependOn(&b.addRunArtifact(snapshot_fuzz).step);
    corpora.dependOn(&b.addRunArtifact(snapshot_fuzz).step);

    // The shell's fuzz targets (tests/shell/fuzz.zig). test-corpora runs every corpus from one
    // binary. The fuzzer searches only the first fuzz test of a binary, so -Dshell-fuzz=NAME
    // builds a binary of that target alone for zig build fuzz-shell --fuzz=N.
    {
        const only = b.option([]const u8, "shell-fuzz", "One shell fuzz target for fuzz-shell, such as awk");
        const fuzz_volume = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig") });
        const shell_fuzz = b.addTest(.{
            .name = "shell-fuzz",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/shell/fuzz.zig"),
                .target = target,
                .optimize = .ReleaseSafe,
                .imports = &.{
                    .{ .name = "shell", .module = shellModule(b, fuzz_volume) },
                    .{ .name = "files", .module = fuzz_volume },
                },
            }),
            .filters = if (only) |name| &.{b.fmt("fuzz: {s}", .{name})} else &.{},
        });
        const shell_corpus = b.addRunArtifact(shell_fuzz);
        b.step("fuzz-shell", "Fuzz the shell: zig build fuzz-shell -Dshell-fuzz=NAME --fuzz[=N]").dependOn(&shell_corpus.step);
        corpora.dependOn(&shell_corpus.step);
    }

    // Python's fuzz targets (tests/python/fuzz.zig), the compiler, the machine and the LZMA decoder,
    // on the same plan as the shell's: test-corpora runs every corpus, and -Dpython-fuzz=NAME
    // builds one target for zig build fuzz-python --fuzz=N.
    {
        const only = b.option([]const u8, "python-fuzz", "One Python fuzz target for fuzz-python: compile, run or lzma");
        const python_fuzz = b.addTest(.{
            .name = "python-fuzz",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/python/fuzz.zig"),
                .target = target,
                .optimize = .ReleaseSafe,
                .imports = &.{.{ .name = "python", .module = pythonModule(b, target, .ReleaseSafe) }},
            }),
            .filters = if (only) |name| &.{b.fmt("fuzz: {s}", .{name})} else &.{},
        });
        const python_corpus = b.addRunArtifact(python_fuzz);
        b.step("fuzz-python", "Fuzz Python: zig build fuzz-python -Dpython-fuzz=NAME --fuzz[=N]").dependOn(&python_corpus.step);
        corpora.dependOn(&python_corpus.step);
    }

    const type_fuzz = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/typescript.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{.{ .name = "cell", .module = host_cell }},
    }) });
    const type_corpus = b.addRunArtifact(type_fuzz);
    b.step("fuzz-typescript", "Fuzz type erasure through a cell").dependOn(&type_corpus.step);
    corpora.dependOn(&type_corpus.step);

    // Forged cell snapshots with a fresh checksum, thawed and continued (tests/thaw_fuzz.zig).
    const thaw_fuzz = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/thaw_fuzz.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{ .{ .name = "cell", .module = host_cell }, .{ .name = "js", .module = host_js } },
    }) });
    const thaw_corpus = b.addRunArtifact(thaw_fuzz);
    b.step("fuzz-thaw", "Fuzz thawing forged cell snapshots: zig build fuzz-thaw --fuzz[=N]").dependOn(&thaw_corpus.step);
    corpora.dependOn(&thaw_corpus.step);

    // Tidy: layering, banned APIs, prose, and formatting.
    const tidy_run = parallel(b.addRunArtifact(devTool(b, "tidy", "tools/tidy.zig", &.{})));
    tidy_run.setCwd(b.path("."));
    const fmt = b.addFmt(.{ .paths = &.{ b.path("build.zig"), b.path("src"), b.path("tools"), b.path("tests"), b.path("bench"), b.path("examples") }, .check = true });
    const tidy = b.step("tidy", "Check layering, banned APIs, prose, and formatting");
    tidy.dependOn(&tidy_run.step);
    tidy.dependOn(&fmt.step);

    // The SDKs' shared codes, names and bounds come from one contract (src/abi/contract.zon).
    const abi_tool = devTool(b, "abi", "tools/abi.zig", &.{});
    const abi_write = b.addRunArtifact(abi_tool);
    abi_write.has_side_effects = true;
    abi_write.addFileArg(b.path("src/abi/contract.zon"));
    abi_write.setCwd(b.path("."));
    abi_write.addArg(".");
    b.step("abi", "Write each SDK's table from src/abi/contract.zon").dependOn(&abi_write.step);
    const abi_check = parallel(b.addRunArtifact(abi_tool));
    abi_check.setCwd(b.path("."));
    abi_check.addFileArg(b.path("src/abi/contract.zon"));
    abi_check.addArgs(&.{ ".", "--check" });
    b.step("abi-check", "Require each SDK's table to match src/abi/contract.zon").dependOn(&abi_check.step);
    tidy.dependOn(&abi_check.step);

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
        run.addArg(model.dir);
        if (!model.mutants) run.addArg("--model");
        trace.dependOn(&run.step);
        if (!model.mutants) continue;
        const tree_run = b.addRunArtifact(mutate_exe);
        tree_run.setCwd(b.path("."));
        tree_run.addArgs(&.{ b.fmt("{s}/tla/mutations.json", .{model.dir}), "--tree", b.graph.zig_exe, "--shard", b.fmt("{d}/{d}", .{ mutate_shard.index, mutate_shard.count }) });
        tree_run.has_side_effects = true;
        // One tree copy at a time: every packet's run writes `/tmp/zembed-mutant-tree`.
        if (last_tree_run) |prev| tree_run.step.dependOn(&prev.step);
        last_tree_run = tree_run;
        mutants.dependOn(&tree_run.step);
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
        for (models) |model| {
            if (!model.lean) continue;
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
            .table = "specs/core/008-mounts/lean/mutations.json",
            .name = "proofs-mounts",
            .check = &.{ "specs/javascript/018-cells/lean/proofs_check.sh", lean_exe, "specs/core/008-mounts/lean/Mounts.lean" },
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
            .name = "proofs-js-execution",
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
    const sim_seed = b.option(u64, "seed", "First simulation seed (default 0)");
    const sim_seeds = b.option(u64, "seeds", "Seeds to run (default the simulation's, or 1 with -Dseed)");
    const sim_shard = parseShard(b.option([]const u8, "sim-shard", "Run only part I of N of the seeds, as I/N (default 0/1)") orelse "0/1");
    // Nightly runs each simulation in its own jobs, so a job compiles one simulation.
    const sim_only = b.option([]const u8, "sim-only", "Run only these comma-separated simulations: zembed, shell, inspect, store, durability, budget");
    // ReleaseSafe, as shipped, with every safety check: 400 seeds took 79 s with the build on 4
    // cores, where a Debug build took 4 minutes to run them. A planted bug whose check runs few
    // seeds takes Debug: the durability sim compiled in 8 s and ran its 129 seeds in 5 s, where
    // its ReleaseSafe compile took 4 minutes.
    const sim_mode = b.option(std.builtin.OptimizeMode, "sim-optimize", "Mode of the simulations (default safe)") orelse .safe;
    // Each seed runs one cell five times or so, about 50 ms in Debug. Odd seeds walk the cases of
    // tests/js, so 200 seeds reach the first 100. `mutate_seeds` covers each planted bug's first
    // failing seed about twice over. Each seed in `failed_seeds` once failed, in CI or by hand,
    // and runs with the gate seeds.
    const Sim = struct { seeds: u64, gate_seeds: u64, failed_seeds: []const u64, mutate_seeds: u64, tables: []const []const u8 };
    const sim: Sim = .{ .seeds = 4000, .gate_seeds = 400, .failed_seeds = &.{ 444813797, 1719070223, 20808018199, 20809018476 }, .mutate_seeds = 200, .tables = &.{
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
        // The same driver behind blood/tools/replay/record.zig, for `conform --replay`.
        recorders(b, sim_cell);
        const count = sim_seeds orelse if (sim_seed != null) 1 else if (full) sim.seeds else sim.gate_seeds;
        if (selected(sim_only, "zembed") and simRuns(b, sim_step, exe, .{ .first = sim_seed orelse 0, .count = count, .shard = sim_shard, .trace = sim_seed != null and sim_seeds == null }) == 0)
            std.debug.panic("empty simulation shard", .{});
        if (selected(sim_only, "zembed") and sim_seed == null and sim_shard.index == 0) for (sim.failed_seeds) |failed| {
            const run = parallel(b.addRunArtifact(exe));
            run.setCwd(b.path("."));
            run.addArgs(&.{ b.fmt("{d}", .{failed}), "1" });
            sim_step.dependOn(&run.step);
        };
        tests.simulation(b, exe, sim_step);
        coverage.sim = exe;
        var offset: u32 = 0;
        if (selected(only_packets, "sim-zembed")) {
            // The unpatched check reuses the sim binary above, ReleaseSafe and already built, over
            // the mutants' seeds, and occupies the first shard slot. Each mutant builds its sim
            // Debug, which compiled in 1.7 s where ReleaseSafe took 57 s on 4 cores, and stops at
            // its first failing seed. The sim is deterministic, so a seed fails in both modes.
            if (mutate_shard.index == 0) {
                const clean = parallel(b.addRunArtifact(exe));
                clean.setName("mutate sim-zembed unpatched");
                clean.setCwd(b.path("."));
                clean.addArgs(&.{ "0", b.fmt("{d}", .{sim.mutate_seeds}) });
                mutate.dependOn(&clean.step);
            }
            offset += 1;
            for (sim.tables) |table| {
                const sim_check: []const []const u8 = &.{ "tests/sim/zembed_check.sh", b.graph.zig_exe, "0", b.fmt("{d}", .{sim.mutate_seeds}) };
                offset += plantAll(b, .{ .step = mutate, .exe = mutate_exe, .table = b.fmt("{s}.mutations.json", .{table}), .name = b.fmt("sim-{s}", .{std.fs.path.basename(table)}), .check = sim_check, .after = &.{}, .shard = mutate_shard, .clean = false, .offset = offset });
            }
        }
    }

    // The shell's simulation (tests/sim/shell.zig): its root declares the schedule and fault
    // hooks of src/shell/jobs.zig and src/files/volume.zig, which no shipped root declares. It
    // runs beside the zembed sim over the same seed options, and its planted bugs join
    // `mutate` as `sim-shell`.
    {
        const ShellSim = struct { seeds: u64, gate_seeds: u64, mutate_seeds: u64, tables: []const []const u8 };
        const shell_sim: ShellSim = .{ .seeds = 2000, .gate_seeds = 200, .mutate_seeds = 200, .tables = &.{
            "tests/sim/shell_jobs",
            "tests/sim/shell_interp",
        } };
        const sim_volume = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig") });
        const exe = b.addExecutable(.{ .name = "shell_sim", .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim/shell.zig"),
            .target = b.graph.host,
            .optimize = sim_mode,
            .imports = &.{
                .{ .name = "shell", .module = shellModule(b, sim_volume) },
                .{ .name = "files", .module = sim_volume },
            },
        }) });
        check.dependOn(&exe.step);
        if (selected(sim_only, "shell")) _ = simRuns(b, sim_step, exe, .{ .first = sim_seed orelse 0, .count = sim_seeds orelse if (sim_seed != null) 1 else if (full) shell_sim.seeds else shell_sim.gate_seeds, .shard = sim_shard, .trace = false, .cwd = false });
        if (selected(only_packets, "sim-shell")) {
            var offset: u32 = 0;
            for (shell_sim.tables) |table| {
                // ReleaseSafe: the unpatched run takes 200 seeds, which Debug runs too slowly.
                const shell_check: []const []const u8 = &.{ "tests/sim/shell_check.sh", b.graph.zig_exe, "0", b.fmt("{d}", .{shell_sim.mutate_seeds}), "tests/sim/shell.zig", "ReleaseSafe" };
                // The unpatched check takes the slot after the first table's bugs, so the next
                // table starts after it and a shard of nine holds two runs each.
                offset += plantAll(b, .{ .step = mutate, .exe = mutate_exe, .table = b.fmt("{s}.mutations.json", .{table}), .name = b.fmt("sim-{s}", .{std.fs.path.basename(table)}), .check = shell_check, .after = &.{}, .shard = mutate_shard, .clean = offset == 0, .offset = offset }) + @intFromBool(offset == 0);
            }
        }
    }

    // The inspection's simulation (tests/sim/inspect.zig): its root declares the dispatch hook
    // of src/shell/interp.zig, which no shipped root declares, and compares `shell.inspect`
    // with the commands each run reaches. Its planted bugs join `mutate` as `sim-inspect`.
    {
        const InspectSim = struct { seeds: u64, gate_seeds: u64, mutate_seeds: u64, tables: []const []const u8 };
        const inspect_sim: InspectSim = .{ .seeds = 20000, .gate_seeds = 2000, .mutate_seeds = 200, .tables = &.{
            "tests/sim/shell_inspect",
            "tests/sim/inspect_interp",
        } };
        const sim_volume = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig") });
        const exe = b.addExecutable(.{ .name = "inspect_sim", .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim/inspect.zig"),
            .target = b.graph.host,
            .optimize = sim_mode,
            .imports = &.{
                .{ .name = "shell", .module = shellModule(b, sim_volume) },
                .{ .name = "files", .module = sim_volume },
            },
        }) });
        check.dependOn(&exe.step);
        if (selected(sim_only, "inspect")) _ = simRuns(b, sim_step, exe, .{ .first = sim_seed orelse 0, .count = sim_seeds orelse if (sim_seed != null) 1 else if (full) inspect_sim.seeds else inspect_sim.gate_seeds, .shard = sim_shard, .trace = false, .cwd = false });
        if (selected(only_packets, "sim-inspect")) {
            var offset: u32 = 0;
            for (inspect_sim.tables) |table| {
                const inspect_check: []const []const u8 = &.{ "tests/sim/shell_check.sh", b.graph.zig_exe, "0", b.fmt("{d}", .{inspect_sim.mutate_seeds}), "tests/sim/inspect.zig" };
                offset += plantAll(b, .{ .step = mutate, .exe = mutate_exe, .table = b.fmt("{s}.mutations.json", .{table}), .name = b.fmt("sim-{s}", .{std.fs.path.basename(table)}), .check = inspect_check, .after = &.{}, .shard = mutate_shard, .clean = offset == 0, .offset = offset });
            }
        }
    }

    // The store's simulation (tests/sim/store.zig): owners of one machine through the Zig SDK
    // over a memory store, with kills before dispatch, after send and after receipt. The
    // takeover packet's planted bugs name it through this step.
    {
        const StoreSim = struct { seeds: u64, gate_seeds: u64 };
        const store_sim: StoreSim = .{ .seeds = 2000, .gate_seeds = 200 };
        const backend = jsCellModule(b, b.graph.host, sim_mode, realm_stored);
        const files = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig"), .target = b.graph.host, .optimize = sim_mode });
        const store_sdk = b.createModule(.{
            .root_source_file = b.path("src/sdk/root.zig"),
            .target = b.graph.host,
            .optimize = sim_mode,
            .imports = &.{
                .{ .name = "backend", .module = backend },
                .{ .name = "abi", .module = abiModule(b) },
                .{ .name = "files", .module = files },
                .{ .name = "shell", .module = shellModule(b, files) },
                .{ .name = "python", .module = pythonNone(b) },
            },
        });
        const exe = b.addExecutable(.{ .name = "store_sim", .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim/store.zig"),
            .target = b.graph.host,
            .optimize = sim_mode,
            .imports = &.{.{ .name = "sdk", .module = store_sdk }},
        }) });
        check.dependOn(&exe.step);
        if (selected(sim_only, "store")) _ = simRuns(b, sim_step, exe, .{ .first = sim_seed orelse 0, .count = sim_seeds orelse if (sim_seed != null) 1 else if (full) store_sim.seeds else store_sim.gate_seeds, .shard = sim_shard, .trace = sim_seed != null and sim_seeds == null });
    }

    // The durable handoff simulation (tests/sim/durability.zig): two Brain steps with a kill
    // at each boundary, over JavaScript, shell and Python cells in memory or a store, a stored
    // apply, a raw restore, nested IDs, a replay, and stored scripts killed at their commits
    // and between slices or fenced by a takeover, blocked synchronous calls, and a backend
    // write whose reply a kill loses. Its seeds cover every schedule, and the durability
    // packet's planted bugs name `sim-durability`.
    {
        const seeds: u64 = 129;
        // Node's library supplies the synchronous file calls and `sync` tools a Brain blocks on.
        const node: Selection = .{ .lib = .node };
        const node_images = buildImages(b, image_tools, imageScripts(b, node, &.{}), "", node);
        const backend = jsCellModule(b, b.graph.host, sim_mode, node_images.stored);
        const files = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig"), .target = b.graph.host, .optimize = sim_mode });
        const durable_sdk = b.createModule(.{
            .root_source_file = b.path("src/sdk/root.zig"),
            .target = b.graph.host,
            .optimize = sim_mode,
            .imports = &.{
                .{ .name = "backend", .module = backend },
                .{ .name = "abi", .module = abiModule(b) },
                .{ .name = "files", .module = files },
                .{ .name = "shell", .module = shellModule(b, files) },
                .{ .name = "python", .module = pythonModule(b, b.graph.host, sim_mode) },
            },
        });
        const exe = b.addExecutable(.{ .name = "durability_sim", .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim/durability.zig"),
            .target = b.graph.host,
            .optimize = sim_mode,
            .imports = &.{.{ .name = "sdk", .module = durable_sdk }},
        }) });
        check.dependOn(&exe.step);
        const own = b.step("sim-durability", "Kill one Brain step at each boundary across JavaScript, shell and Python");
        _ = simRuns(b, own, exe, .{ .first = sim_seed orelse 0, .count = sim_seeds orelse if (sim_seed != null) 1 else seeds, .shard = sim_shard, .trace = sim_seed != null and sim_seeds == null });
        if (selected(sim_only, "durability")) sim_step.dependOn(own);
    }

    // The call tree's budget simulation (tests/sim/budget.zig): fans, chains and manual shells
    // across JavaScript, shell and Python against costs measured on the host. Its seeds cover
    // every schedule, and the budget packet's planted bugs name `sim-budget`.
    {
        const seeds: u64 = 60;
        // Each seed here once failed, in CI or by hand, and runs with the first seeds.
        const failed_seeds = [_]u64{20808018462};
        const backend = jsCellModule(b, b.graph.host, sim_mode, realm_stored);
        const files = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig"), .target = b.graph.host, .optimize = sim_mode });
        const budget_sdk = b.createModule(.{
            .root_source_file = b.path("src/sdk/root.zig"),
            .target = b.graph.host,
            .optimize = sim_mode,
            .imports = &.{
                .{ .name = "backend", .module = backend },
                .{ .name = "abi", .module = abiModule(b) },
                .{ .name = "files", .module = files },
                .{ .name = "shell", .module = shellModule(b, files) },
                .{ .name = "python", .module = pythonModule(b, b.graph.host, sim_mode) },
            },
        });
        const exe = b.addExecutable(.{ .name = "budget_sim", .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim/budget.zig"),
            .target = b.graph.host,
            .optimize = sim_mode,
            .imports = &.{.{ .name = "sdk", .module = budget_sdk }},
        }) });
        check.dependOn(&exe.step);
        const own = b.step("sim-budget", "Spend one budget across a tree of JavaScript, shell and Python");
        _ = simRuns(b, own, exe, .{ .first = sim_seed orelse 0, .count = sim_seeds orelse if (sim_seed != null) 1 else seeds, .shard = sim_shard, .trace = sim_seed != null and sim_seeds == null, .cwd = false });
        if (sim_seed == null and sim_shard.index == 0) for (failed_seeds) |failed| {
            const again = parallel(b.addRunArtifact(exe));
            again.addArgs(&.{ b.fmt("{d}", .{failed}), "1" });
            own.dependOn(&again.step);
        };
        if (selected(sim_only, "budget")) sim_step.dependOn(own);
    }

    // The C API bridge (src/python/capi) through the Zig SDK, on a core that links the test
    // extension of tests/python/capi/ext. Expected outputs come from CPython 3.15.
    {
        const backend = jsCellModule(b, b.graph.host, .ReleaseSafe, realm_stored);
        const files = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig"), .target = b.graph.host, .optimize = .ReleaseSafe });
        const capi_sdk = b.createModule(.{
            .root_source_file = b.path("src/sdk/root.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
            .imports = &.{
                .{ .name = "backend", .module = backend },
                .{ .name = "abi", .module = abiModule(b) },
                .{ .name = "files", .module = files },
                .{ .name = "shell", .module = shellModule(b, files) },
                .{ .name = "python", .module = pythonCapiModule(b, b.graph.host, .ReleaseSafe) },
            },
        });
        const capi_tests = b.addTest(.{
            .name = "sdk-capi",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/sdk/capi.test.zig"),
                .target = b.graph.host,
                .optimize = .Debug,
                .imports = &.{.{ .name = "sdk", .module = capi_sdk }},
            }),
            .filters = if (b.option([]const u8, "capi-filter", "C API tests whose name holds this text")) |text| &.{text} else &.{},
        });
        capi_tests.root_module.addAnonymousImport("capi_cases", .{ .root_source_file = b.path("tests/python/capi/cases.zig") });
        check.dependOn(&capi_tests.step);
        b.step("test:zig:capi", "The C API bridge through the Zig SDK on the test extension").dependOn(&b.addRunArtifact(capi_tests).step);
    }

    // The C API bridge's simulation (tests/sim/capi.zig): scripts against the test extension
    // under drawn fuel slices, collections, C heap faults and small heaps. The capi packet's
    // planted bugs name `sim-capi`.
    {
        const seeds: u64 = 40;
        const exe = b.addExecutable(.{ .name = "capi_sim", .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sim/capi.zig"),
            .target = b.graph.host,
            .optimize = sim_mode,
            .imports = &.{.{ .name = "python", .module = pythonCapiModule(b, b.graph.host, sim_mode) }},
        }) });
        check.dependOn(&exe.step);
        const own = b.step("sim-capi", "Run C extension scripts under drawn collections, slices and C heap faults");
        _ = simRuns(b, own, exe, .{ .first = sim_seed orelse 0, .count = sim_seeds orelse if (sim_seed != null) 1 else seeds, .shard = sim_shard, .trace = sim_seed != null and sim_seeds == null, .cwd = false });
        // Seeds that once failed: 292 read a null work stack after a C heap fault in `commit`.
        if (sim_seed == null and sim_shard.index == 0) for ([_]u64{292}) |failed| {
            const run = parallel(b.addRunArtifact(exe));
            run.addArgs(&.{ b.fmt("{d}", .{failed}), "1" });
            own.dependOn(&run.step);
        };
        if (selected(sim_only, "capi")) sim_step.dependOn(own);
    }

    // The C API bridge's fuzz target (tests/python/capi/fuzz.zig): programs of C API calls
    // that the test extension runs. test-corpora runs its corpus, and fuzz-capi searches.
    {
        const capi_fuzz = b.addTest(.{
            .name = "capi-fuzz",
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/python/capi/fuzz.zig"),
                .target = b.graph.host,
                .optimize = .ReleaseSafe,
                .imports = &.{.{ .name = "python", .module = pythonCapiModule(b, b.graph.host, .ReleaseSafe) }},
            }),
        });
        const capi_corpus = b.addRunArtifact(capi_fuzz);
        b.step("fuzz-capi", "Fuzz the C API bridge: zig build fuzz-capi --fuzz[=N]").dependOn(&capi_corpus.step);
        corpora.dependOn(&capi_corpus.step);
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
    const budget_tool = devTool(b, "budget", "bench/budget.zig", &.{});
    const native_budget = b.step("budget-native", "Check the stripped native cell size");
    const native_run = parallel(b.addRunArtifact(budget_tool));
    native_run.addFileArg(b.path("bench/budgets.zon"));
    native_run.addArg("cell_bytes");
    native_run.addArtifactArg(budget_cell);
    native_budget.dependOn(&native_run.step);
    if (core_wasm_paths[2]) |path| {
        const intl_run = parallel(b.addRunArtifact(budget_tool));
        intl_run.addFileArg(b.path("bench/budgets.zon"));
        intl_run.addArg("intl_wasm_bytes");
        intl_run.addFileArg(path);
        intl_budget.dependOn(&intl_run.step);
    }

    const budget_run = parallel(b.addRunArtifact(budget_tool));
    budget_run.addFileArg(b.path("bench/budgets.zon"));
    budget_run.addArg("wasm_bytes");
    budget_run.addFileArg(cell_wasm);
    budget_run.addArg("typed_wasm_bytes");
    budget_run.addFileArg(typed_wasm);
    if (core_wasm_paths[0]) |path| {
        budget_run.addArg("core_wasm_bytes");
        budget_run.addFileArg(path);
    }
    if (core_wasm_paths[1]) |path| {
        budget_run.addArg("core_sh_wasm_bytes");
        budget_run.addFileArg(path);
    }
    if (core_wasm_paths[3]) |path| {
        budget_run.addArg("core_py_wasm_bytes");
        budget_run.addFileArg(path);
    }
    const budget = b.step("budget", "Check the sizes of zembed-cell and zembed-cell.wasm against bench/budgets.zon");
    budget.dependOn(native_budget);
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
    benchmarks.dependOn(&smoke.step);
    // The shell benchmark (bench/shells): Zembed's shell through the Zig SDK, ReleaseSafe and
    // stripped whatever the command line's mode, beside bash, dash, psh and just-bash.
    const shell_files = b.createModule(.{
        .root_source_file = b.path("src/files/volume.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
    });
    const shell_sdk = b.createModule(.{
        .root_source_file = b.path("src/sdk/root.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .imports = &.{
            .{ .name = "backend", .module = host_cell },
            .{ .name = "abi", .module = abiModule(b) },
            .{ .name = "files", .module = shell_files },
            .{ .name = "shell", .module = shellModule(b, shell_files) },
            .{ .name = "python", .module = pythonNone(b) },
        },
    });
    const shell_host = hostTool(b, "bench-shell-host", "bench/shells/host.zig", &.{
        .{ .name = "sdk", .module = shell_sdk },
    });
    shell_host.root_module.strip = true;
    // The Python benchmark (bench/python): Zembed's Python through the Zig SDK, beside
    // CPython, PyPy, RustPython and MicroPython.
    const python_host = hostTool(b, "bench-python-host", "bench/python/host.zig", &.{
        .{ .name = "sdk", .module = b.createModule(.{
            .root_source_file = b.path("src/sdk/root.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{
                .{ .name = "backend", .module = host_cell },
                .{ .name = "abi", .module = abiModule(b) },
                .{ .name = "files", .module = shell_files },
                .{ .name = "shell", .module = shellModule(b, shell_files) },
                .{ .name = "python", .module = pythonImport(b, false) },
            },
        }) },
    });
    python_host.root_module.strip = true;
    const python_bench_step = b.step("bench-python", "Install Zembed's host for bench/python/run.py");
    python_bench_step.dependOn(&b.addInstallArtifact(python_host, .{}).step);
    const python_usage = hostTool(b, "bench-python-usage", "bench/python/usage.zig", &.{});
    python_bench_step.dependOn(&b.addInstallArtifact(python_usage, .{}).step);
    const shell_runner = hostTool(b, "shell-metrics", "bench/shells/runner.zig", &.{});
    for ([_]*std.Build.Step.Compile{ shell_host, shell_runner }) |exe| {
        binaries.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
    const shell_bench = b.addRunArtifact(shell_runner);
    const shell_metrics = b.addRunArtifact(shell_runner);
    for ([_]*std.Build.Step.Run{ shell_bench, shell_metrics }) |run| {
        run.addArg("--zembed");
        run.addArtifactArg(shell_host);
        run.setCwd(b.path("."));
        run.has_side_effects = true;
    }
    shell_bench.addPassthruArgs();
    const shell_bench_step = b.step("bench-shells", "Compare Zembed's shell with four shells");
    shell_bench_step.dependOn(&shell_bench.step);
    shell_metrics.addArg("--metrics");
    const shell_metrics_step = b.step("shell-metrics", "Time Zembed's shell for Uphill");
    shell_metrics_step.dependOn(&shell_metrics.step);
    const density = hostTool(b, "cell-memory", "bench/memory.zig", &.{.{ .name = "backend", .module = host_cell }});
    const measure = b.addRunArtifact(density);
    measure.addArg(b.option([]const u8, "cells", "Number of concurrent cells") orelse "100");
    measure.has_side_effects = true;
    b.step("cell-memory", "Measure live cell fleets on Linux").dependOn(&measure.step);
    if (b.graph.host.result.os.tag == .linux and b.graph.host.result.cpu.arch == .x86_64) {
        const fleet = parallel(b.addRunArtifact(density));
        fleet.addArg("512");
        benchmarks.dependOn(&fleet.step);
    }
    cell_metrics_run.addArgs(&.{ "--djs", b.option([]const u8, "cell-metrics-djs", "djs CLI binary for the cell metrics") orelse "" });
    cell_metrics_run.addArgs(&.{ "--ibex", b.option([]const u8, "cell-metrics-ibex", "ibex CLI binary for the cell metrics") orelse "" });
    cell_metrics_run.addArg("--wasm");
    cell_metrics_run.addPrefixedFileArg("zembed=", cell_wasm);
    cell_metrics_run.addArgs(&.{ "--wasm", b.fmt("djs={s}", .{b.option([]const u8, "cell-metrics-djs-wasm", "djs's shipped wasm module for the cell metrics") orelse ""}) });
    b.step("cell-metrics", "Measure cells on the engine, djs, and ibex for Uphill").dependOn(&cell_metrics_run.step);

    const verify = b.step("verify", "Compile everything and run the integration checks");
    for ([_]*std.Build.Step{ check, hosts, native_tests, examples, jsdiff, sim_step, tidy, trace, wasm_step, budget }) |s| verify.dependOn(s);
    tests.coverage(b, coverage, devTool(b, "coverage", "tools/coverage.zig", &.{}));
    tests.groups(b, wasm_opt, prebuilt);
    capi.tests(b);
}

/// `zig build recorders`: the programs that write what the Zig engine does with each cell to
/// descriptor 3, which the Blood engine's `conform --replay` reads.
fn recorders(b: *std.Build, cell: *std.Build.Module) void {
    const step = b.step("recorders", "Install the recorders that blood/apps/conform replays");
    const record = b.createModule(.{ .root_source_file = b.path("blood/tools/replay/record.zig"), .target = b.graph.host, .optimize = .ReleaseSafe, .imports = &.{
        .{ .name = "real_cell", .module = cell },
        .{ .name = "real_js", .module = cell.import_table.get("js").? },
    } });
    const roots = [_][2][]const u8{
        .{ "record-sim", "tests/sim/zembed.zig" },
        .{ "record-forge", "blood/tools/replay/forge.zig" },
        .{ "record-pairs", "tests/migration/pairs.zig" },
        .{ "record-syntax", "blood/tools/replay/syntax.zig" },
        .{ "record-thaw", "tests/thaw_fuzz.zig" },
        .{ "record-types", "tests/typescript.zig" },
    };
    for (roots) |root| {
        const module = b.createModule(.{ .root_source_file = b.path(root[1]), .target = b.graph.host, .optimize = .ReleaseSafe, .imports = &.{
            .{ .name = "cell", .module = record },
            .{ .name = "js", .module = record },
            .{ .name = "jsgen", .module = b.createModule(.{ .root_source_file = b.path("tools/jsgen.zig"), .target = b.graph.host, .optimize = .ReleaseSafe }) },
        } });
        const fuzz = std.mem.eql(u8, root[0], "record-thaw") or std.mem.eql(u8, root[0], "record-types");
        const exe = if (fuzz) b.addTest(.{ .name = root[0], .root_module = module }) else b.addExecutable(.{ .name = root[0], .root_module = module });
        step.dependOn(&b.addInstallArtifact(exe, .{}).step);
    }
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
        .link_libc = target.result.os.tag != .linux and target.result.os.tag != .freestanding,
        .imports = &.{
            .{ .name = "js", .module = js },
            .{ .name = "realm_image", .module = realm_image },
            .{ .name = "cellrun", .module = cellrun },
            .{ .name = "intl", .module = intlModule(b, target, optimize) },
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
    selection: Selection,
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
    features.addOption(u32, "lib", @backingInt(selection.lib));
    features.addOption(bool, "intl", selection.intl);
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
    // Flat code lays out its blocks again, which saves 5,800 bytes. Hoist repeated constants
    // into locals before the final function ordering.
    const run = b.addSystemCommand(&.{
        wasm_opt,                            "--flatten",                "--rereloop",
        "-Oz",                               "--converge",               "--strip-debug",
        "--strip-producers",                 "--enable-bulk-memory-opt", "--enable-call-indirect-overlong",
        "--enable-extended-const",           "--enable-multivalue",      "--enable-mutable-globals",
        "--enable-nontrapping-float-to-int", "--enable-sign-ext",        "--const-hoisting",
        "--reorder-functions",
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

const SimRuns = struct { first: u64, count: u64, shard: Shard, trace: bool, cwd: bool = true };

/// Adds shard `shard` of seeds `first` to `first + count` to `step`, in eight runs of one binary
/// so -j keeps every core busy and a slow batch holds one core. A traced replay is one run.
/// Returns how many seeds the shard holds, the last shard fewer.
fn simRuns(b: *std.Build, step: *std.Build.Step, exe: *std.Build.Step.Compile, sim: SimRuns) u64 {
    const chunk = std.math.divCeil(u64, sim.count, sim.shard.count) catch unreachable;
    const skip = @min(sim.count, chunk * sim.shard.index);
    const length = @min(chunk, sim.count - skip);
    const batch = @max(1, std.math.divCeil(u64, length, 8) catch unreachable);
    var start: u64 = 0;
    while (start < length) : (start += batch) {
        const run = b.addRunArtifact(exe);
        if (sim.cwd) run.setCwd(b.path("."));
        run.addArg(b.fmt("{d}", .{sim.first + skip + start}));
        run.addArg(b.fmt("{d}", .{@min(batch, length - start)}));
        if (sim.trace) {
            run.addArg("--trace");
            run.has_side_effects = true;
        } else _ = parallel(run);
        step.dependOn(&run.step);
    }
    return length;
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

/// The Python interpreter for a module that imports it, which sets its target and mode, with
/// the C API bridge when `bridge` is set.
fn pythonImport(b: *std.Build, bridge: bool) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/python/root.zig"),
        .imports = &.{
            .{ .name = "python_image", .module = pythonImage(b) },
            .{ .name = "python_capi", .module = capiOptions(b, bridge) },
        },
    });
}

/// The `python_capi` options of a Python module: whether it links the C API bridge
/// (src/python/capi). Without it, the bridge's files stay unanalyzed.
fn capiOptions(b: *std.Build, enabled: bool) *std.Build.Module {
    const name = if (enabled) "python-capi-on" else "python-capi-off";
    if (b.modules.get(name)) |module| return module;
    const options = b.addOptions();
    options.addOption(bool, "enabled", enabled);
    const check = enabled and (b.option(bool, "capi-check", "Check red zones around each C heap block of a core built with -Dpy-ext") orelse false);
    options.addOption(bool, "checked", check);
    const module = options.createModule();
    b.modules.put(b.graph.arena, name, module) catch @panic("out of memory");
    return module;
}

/// The `python_capi` options of the test extension's builds, which always check the C
/// heap's red zones (src/python/capi/cheap.zig).
fn capiCheckedOptions(b: *std.Build) *std.Build.Module {
    if (b.modules.get("python-capi-checked")) |module| return module;
    const options = b.addOptions();
    options.addOption(bool, "enabled", true);
    options.addOption(bool, "checked", true);
    const module = options.createModule();
    b.modules.put(b.graph.arena, "python-capi-checked", module) catch @panic("out of memory");
    return module;
}

/// The Python interpreter with the C API bridge and the test extension of
/// tests/python/capi/ext, compiled through the C runtime as a core with `-Dpy-ext` is. The
/// runtime's C++ half unwinds through the host's unwinder, as in a Rust or Swift host, so the
/// test host links libc++ beside it.
fn pythonCapiModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/python/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libcpp = true,
        .imports = &.{
            .{ .name = "python_image", .module = pythonImage(b) },
            .{ .name = "python_capi", .module = capiCheckedOptions(b) },
        },
    });
    capi.linkDir(b, module, b.root.joinString(b.allocator, "tests/python/capi/ext") catch @panic("out of memory"));
    return module;
}

/// The Python startup image (src/python/image.zig), which tools/pyimage.zig records from a
/// machine that ran the prelude on the same sources, so every change to them flows in. The
/// tool links the interpreter with an empty image, from which a machine boots instead. Wasm
/// builds embed the stored image too, since the packed module expands its data once per
/// instance, and expanding a deflate stream took 20 ms on every machine start.
fn pythonImage(b: *std.Build) *std.Build.Module {
    if (b.modules.get("python-image")) |module| return module;
    const empty = b.addWriteFiles().add("empty.zig", "pub const bytes = \"\";\n");
    const none = b.createModule(.{ .root_source_file = empty });
    const bootstrap = b.createModule(.{
        .root_source_file = b.path("src/python/root.zig"),
        .imports = &.{
            .{ .name = "python_image", .module = none },
            .{ .name = "python_capi", .module = capiOptions(b, false) },
        },
    });
    const tool = devTool(b, "pyimage", "tools/pyimage.zig", &.{.{ .name = "python", .module = bootstrap }});
    const run = b.addRunArtifact(tool);
    const files = b.addWriteFiles();
    _ = files.addCopyFile(run.addOutputFileArg("python.img"), "python.img");
    const source = files.add("image.zig", "pub const bytes = @embedFile(\"python.img\");\n");
    return b.addModule("python-image", .{ .root_source_file = source });
}

/// The stand-in for Python in a build without it. The SDK refuses `py` there.
fn pythonNone(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/python/none.zig") });
}

/// The Python interpreter (src/python), which only builds that select it import.
fn pythonModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path("src/python/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "python_image", .module = pythonImage(b) },
            .{ .name = "python_capi", .module = capiOptions(b, false) },
        },
    });
}

/// The shell on one volume module, with its utilities.
/// The Apple targets the Swift SDK ships on, each with the slice name of its install directory.
/// The OS versions are the package's minimums in `Package.swift` and `bindings/swift/Package.swift`.
const swift_targets = [_]struct { name: []const u8, query: std.Target.Query }{
    .{ .name = "macos-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 14, .minor = 0, .patch = 0 } } } },
    .{ .name = "macos-x86_64", .query = .{ .cpu_arch = .x86_64, .os_tag = .macos, .os_version_min = .{ .semver = .{ .major = 14, .minor = 0, .patch = 0 } } } },
    .{ .name = "ios-arm64", .query = .{ .cpu_arch = .aarch64, .os_tag = .ios, .os_version_min = .{ .semver = .{ .major = 17, .minor = 0, .patch = 0 } } } },
    .{ .name = "ios-arm64-simulator", .query = .{ .cpu_arch = .aarch64, .os_tag = .ios, .abi = .simulator, .os_version_min = .{ .semver = .{ .major = 17, .minor = 0, .patch = 0 } } } },
};

/// The runtime core's static C library for `target`, in its own module graph so the engine
/// compiles for that target.
/// One core module for JavaScript hosts: the freestanding reactor through `wasm-opt -Oz`, with
/// its data segments packed for the start function to expand.
fn coreWasm(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    wasm_opt: []const u8,
    pack: *std.Build.Step.Compile,
    realm: *std.Build.Module,
    abi: *std.Build.Module,
    name: []const u8,
    with_shell: bool,
    with_python: bool,
    extensions: ?[]const u8,
) std.Build.LazyPath {
    const lib = coreLibrary(b, target, .small, realm, abi, false, with_shell, with_python, true, extensions);
    const core_wasm = b.addExecutable(.{ .name = name, .root_module = lib.root_module });
    core_wasm.entry = .disabled;
    core_wasm.rdynamic = true;
    core_wasm.stack_size = 16 << 20;
    core_wasm.root_module.single_threaded = true;
    core_wasm.root_module.unwind_tables = .none;
    // Data and host buffers start above the 16 MiB downward stack. Leave the bottom
    // KiB unused and hoist repeated constants before the final function ordering.
    // A function with one caller inlines only below 400 nodes, so a Wasm engine optimizes
    // the hot paths of a dispatch loop without compiling every cold path inside it.
    // Flat code lays out its blocks again, which saves 3,700 bytes. Binaryen cannot flatten
    // the exception handlers of the C extensions.
    const exceptions = with_python and extensions != null;
    const run = b.addSystemCommand(&.{wasm_opt});
    if (!exceptions) run.addArgs(&.{ "--flatten", "--rereloop" });
    run.addArgs(&.{
        "-Oz",                      "-ocimfs",                         "400",
        "--converge",               "--strip-debug",                   "--strip-producers",
        "--enable-simd",            "--enable-bulk-memory",            "--enable-sign-ext",
        "--enable-mutable-globals", "--enable-extended-const",         "--enable-nontrapping-float-to-int",
        "--enable-multivalue",      "--enable-call-indirect-overlong", "--const-hoisting",
        "--reorder-functions",      "--reorder-locals",                "--low-memory-unused",
    });
    if (exceptions) run.addArg("--enable-exception-handling");
    run.addArtifactArg(core_wasm);
    run.addArg("-o");
    const file = b.fmt("{s}.wasm", .{name});
    const packed_module = b.addRunArtifact(pack);
    packed_module.addArg(b.fmt("{d}", .{core_wasm.stack_size.?}));
    packed_module.addFileArg(run.addOutputFileArg(file));
    return packed_module.addOutputFileArg(file);
}

fn abiModule(b: *std.Build) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/abi/abi.zig") });
}

fn coreLibrary(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    realm: *std.Build.Module,
    abi: *std.Build.Module,
    sqlite: bool,
    with_shell: bool,
    with_python: bool,
    js_host: bool,
    /// The directory of C extensions the Python core links with the C API bridge, or null.
    extensions: ?[]const u8,
) *std.Build.Step.Compile {
    const engine = b.createModule(.{ .root_source_file = b.path("src/zembed.zig"), .target = target, .optimize = optimize });
    const backend = b.createModule(.{
        .root_source_file = b.path("src/cell/cell.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = target.result.os.tag != .linux and target.result.os.tag != .freestanding,
        .imports = &.{
            .{ .name = "js", .module = engine },
            .{ .name = "realm_image", .module = realm },
            .{ .name = "cellrun", .module = b.createModule(.{ .root_source_file = b.path("src/cell/cellrun.zig"), .target = target, .optimize = optimize }) },
            .{ .name = "intl", .module = intlModule(b, target, optimize) },
        },
    });
    const volume = b.createModule(.{ .root_source_file = b.path("src/files/volume.zig"), .target = target, .optimize = optimize });
    // A native core compiles the SDK, the shell and Python as three units, so LLVM builds them
    // at once (src/abi/unit.zig), and the library only archives them. The SDK's unit sees the
    // other two through facades. A Wasm core stays one unit, which inlines across all three.
    const split = !target.result.cpu.arch.isWasm();
    const unit = b.createModule(.{ .root_source_file = b.path("src/abi/unit.zig"), .imports = &.{.{ .name = "files", .module = volume }} });
    const shell_impl = shellModule(b, volume);
    const shell = if (!with_shell) b.createModule(.{
        .root_source_file = b.path("src/shell/none.zig"),
        .imports = &.{.{ .name = "files", .module = volume }},
    }) else if (split) b.createModule(.{
        .root_source_file = b.path("src/shell/split.zig"),
        .imports = &.{ .{ .name = "shell_impl", .module = shell_impl }, .{ .name = "unit", .module = unit } },
    }) else shell_impl;
    const python = if (!with_python) pythonNone(b) else if (split) b.createModule(.{
        .root_source_file = b.path("src/python/split.zig"),
        .imports = &.{.{ .name = "python_impl", .module = pythonImport(b, extensions != null) }},
    }) else pythonImport(b, extensions != null);
    const sdk = b.createModule(.{
        .root_source_file = b.path("src/sdk/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "backend", .module = backend },
            .{ .name = "abi", .module = abi },
            .{ .name = "files", .module = volume },
            .{ .name = "shell", .module = shell },
            .{ .name = "python", .module = python },
            .{ .name = "unit", .module = unit },
        },
    });
    const root = coreModule(b, target, optimize, "src/abi/exports.zig", &.{
        .{ .name = "sdk", .module = sdk },
        .{ .name = "abi", .module = abi },
        .{ .name = "js", .module = engine },
        .{ .name = "cell", .module = backend },
    });
    // A SQLite store links the host's sqlite3, so only a core built with `-Dsqlite` opens one.
    const options = b.addOptions();
    options.addOption(bool, "sqlite", sqlite);
    // A JavaScript host's core imports its callbacks from the module "zembed".
    options.addOption(bool, "js_host", js_host);
    const host_blocks = !js_host and target.result.os.tag == .freestanding and
        target.result.cpu.arch.isWasm() and (b.option(bool, "core-host-blocks", "Link zembed_block_alloc and zembed_block_free for cell memory") orelse false);
    options.addOption(bool, "host_blocks", host_blocks);
    const cache_init = !js_host and target.result.os.tag == .freestanding and
        target.result.cpu.arch.isWasm() and (b.option(bool, "core-cache-init", "Reuse linked image setup only if the prelude and host binding have no external effects or inputs") orelse false);
    options.addOption(bool, "cache_init", cache_init);
    root.addOptions("config", options);
    const lib = b.addLibrary(.{
        .name = "zembedcore",
        .root_module = if (split) b.createModule(.{ .target = target, .optimize = optimize, .pic = true }) else root,
    });
    lib.link_function_sections = true;
    lib.bundle_compiler_rt = true;
    if (!split) {
        if (with_python) if (extensions) |dir| capi.linkDir(b, lib.root_module, dir);
        return lib;
    }
    lib.root_module.addObject(coreUnit(b, "zembedcore-sdk", root));
    // The shell's and Python's units reach the SDK's volumes through a facade.
    const files = b.createModule(.{
        .root_source_file = b.path("src/files/split.zig"),
        .imports = &.{ .{ .name = "files_impl", .module = volume }, .{ .name = "unit", .module = unit } },
    });
    if (with_shell) lib.root_module.addObject(coreUnit(b, "zembedcore-shell", coreModule(b, target, optimize, "src/shell/unit.zig", &.{
        .{ .name = "shell", .module = shellModule(b, files) },
        .{ .name = "unit", .module = unit },
    })));
    if (with_python) {
        const python_unit = coreModule(b, target, optimize, "src/sdk/python_unit.zig", &.{
            .{ .name = "sdk_python", .module = b.createModule(.{ .root_source_file = b.path("src/sdk/python.zig"), .imports = &.{
                .{ .name = "python", .module = pythonImport(b, extensions != null) },
                .{ .name = "files", .module = files },
                .{ .name = "unit", .module = unit },
            } }) },
            .{ .name = "unit", .module = unit },
        });
        lib.root_module.addObject(coreUnit(b, "zembedcore-python", python_unit));
        // The C objects join the archive beside the unit. Merged into the unit, Zig's own
        // ELF linker took 12 minutes in Debug for the test extension, in time quadratic in
        // their count.
        if (extensions) |dir| capi.linkDir(b, lib.root_module, dir);
    }
    return lib;
}

/// The root module of one of a core's units.
fn coreModule(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, root: []const u8, imports: []const std.Build.Module.Import) *std.Build.Module {
    return b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .pic = true,
        .strip = optimize != .debug,
        .imports = imports,
    });
}

/// One unit of a split core (src/abi/unit.zig), which the core's library archives.
fn coreUnit(b: *std.Build, name: []const u8, root: *std.Build.Module) *std.Build.Step.Compile {
    const object = b.addObject(.{ .name = name, .root_module = root });
    object.link_function_sections = true;
    return object;
}

/// The interpreters a core module for JavaScript hosts links beside JavaScript.
const Interpreters = enum { none, sh, py };

fn shellModule(b: *std.Build, volume: *std.Build.Module) *std.Build.Module {
    return b.createModule(.{ .root_source_file = b.path("src/shell/root.zig"), .imports = &.{
        .{ .name = "files", .module = volume },
        .{ .name = "utils", .module = b.createModule(.{ .root_source_file = b.path("src/shell/utils/root.zig") }) },
    } });
}
