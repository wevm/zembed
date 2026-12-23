//! The Verify matrix selects leaves of one graph. A local run shares their prerequisites.
const std = @import("std");
const Build = std.Build;
const Step = Build.Step;
const ts = "bindings/ts";
const store = "specs/core/005-store/dst";
const oracles = ".zig-cache/oracles";

pub fn groups(b: *Build, wasm_opt: []const u8, prebuilt: ?[]const u8) void {
    // Let rustup install the pinned toolchain once before parallel Cargo commands start.
    const toolchain = command(b, &.{ "rustc", "--version" });
    rust(b, &toolchain.step);
    hosts(b, wasm_opt, prebuilt, &toolchain.step);
    group(b, "test:zig:checks", "Compile tools and check examples, style and laws", &.{
        "check-tools", "examples", "tidy", "trace",
    });
    group(b, "test:zig:e2e", "Run corpora, recorded cells and a C ABI host", &.{
        "test-native", "jsdiff", "test-abi",
    });
    group(b, "test:zig:wasm", "Check migration and sizes", &.{ "test-hosts", "wasm", "budget" });
    group(b, "test:zig", "Run the Zig suites", &.{
        "test:zig:checks", "test:zig:e2e",        "test:zig:wasm",
        "test:zig:sdk",    "test:zig:simulation",
    });
    group(b, "test:rust", "Run the Rust suites", &.{ "test:rust:e2e", "test:rust:wasm" });
    group(b, "test:ts", "Run the TypeScript suites", &.{
        "test:ts:e2e", "test:ts:package", "test:ts:conformance",
    });
    // The TypeScript package stages the Intl image, so its budget shares that build.
    group(b, "test:sdk", "Run the SDK suites against one host build", &.{
        "test:ts:e2e", "test:ts:package",     "test:sdk:conformance",
        "test:crash",  "test:sdk:simulation", "budget-intl",
    });
    group(b, "test:e2e", "Run end-to-end tests across languages", &.{
        "test:zig:e2e", "test:rust:e2e", "test:ts:e2e",
    });
    group(b, "test:conformance", "Check JavaScript, TypeScript and SDK parity", &.{
        "test:js", "test:ts:conformance", "test:sdk:conformance",
    });
    group(b, "test:simulation", "Run deterministic simulations", &.{
        "test:zig:simulation", "test:sdk:simulation",
    });
    group(b, "test:wasm", "Check Zig and Rust Wasm hosts", &.{ "test:zig:wasm", "test:rust:wasm" });
    group(b, "test", "Run every Verify suite", &.{
        "test:zig", "test:rust", "test:rust:intl", "test:sdk", "test:ts:conformance", "test:js",
    });
}

fn group(b: *Build, name: []const u8, description: []const u8, steps: []const []const u8) void {
    const parent = b.step(name, description);
    for (steps) |key| parent.dependOn(&b.top_level_steps.get(key).?.step);
}

fn command(b: *Build, argv: []const []const u8) *Step.Run {
    const run = b.addSystemCommand(argv);
    run.step.name = std.mem.join(b.allocator, " ", argv) catch @panic("OOM");
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    run.expectExitCode(0);
    return run;
}

fn rust(b: *Build, toolchain: *Step) void {
    const native = b.step("test:rust:e2e", "Check Rust and run both native libraries");
    native.dependOn(&b.addSystemCommand(&.{ "cargo", "fmt", "--check" }).step);
    native.dependOn(&command(b, &.{
        "cargo", "clippy", "--locked", "--all-targets", "--", "-D", "warnings",
    }).step);
    native.dependOn(&command(b, &.{ "cargo", "test", "--locked", "--all-targets" }).step);
    // The node run also checks line, region and function coverage of the SDK's own sources.
    native.dependOn(&command(b, &.{
        "cargo",                   "llvm-cov",               "--locked",
        "--all-targets",           "--features",             "node",
        "--ignore-filename-regex", "\\.test\\.rs$",          "--summary-only",
        "--fail-under-lines",      "91",                     "--fail-under-regions",
        "91",                      "--fail-under-functions", "91",
    }).step);

    const target = "wasm32-unknown-unknown";
    const install = command(b, &.{ "rustup", "target", "add", target });
    install.step.dependOn(toolchain);
    const build = command(b, &.{
        "cargo", "build", "--locked", "--release", "--target", target,
    });
    for ([_][]const u8{ "cell", "files", "store" }) |name| {
        native.dependOn(&command(b, &.{ "cargo", "run", "--locked", "--example", name }).step);
        build.addArgs(&.{ "--example", name });
    }
    native.dependOn(&command(b, &.{ "cargo", "run", "--locked", "--example", "inputs" }).step);
    native.dependOn(&command(b, &.{ "cargo", "run", "--locked", "--example", "deterministic" }).step);
    native.dependOn(&command(b, &.{ "cargo", "run", "--locked", "--example", "loop" }).step);
    native.dependOn(&command(b, &.{ "cargo", "run", "--locked", "--example", "replay" }).step);
    native.dependOn(&command(b, &.{ "cargo", "run", "--locked", "--example", "images" }).step);
    native.dependOn(&command(b, &.{ "cargo", "run", "--locked", "--example", "pandas" }).step);
    for (native.dependencies.items) |check| check.dependOn(toolchain);
    // Intl's frozen image is most of its realm, so this run checks what nested realms charge.
    // One test target keeps the job under 5 minutes. The skipped tests give a run 2 to 4 MiB of
    // heap, below the Intl realm.
    const intl = command(b, &.{
        "cargo",     "test",
        "--locked",  "--features",
        "node,intl", "--test",
        "sandbox",   "--",
        "--skip",    "child_validation_precedes_guest_effects",
        "--skip",    "guest_js_exec_returns_the_wire_form",
        "--skip",    "handler_runs_narrow_their_children",
        "--skip",    "machine_limits_differ_from_guest_errors",
    });
    // The job runs nothing beside it, so the harness may print which test failed.
    intl.stdio = .inherit;
    intl.step.dependOn(toolchain);
    // A ReleaseSafe Intl core took 5m20s of the job on two cores, and a Debug one 105 s cold.
    intl.setEnvironmentVariable("ZEMBED_CORE_OPTIMIZE", "Debug");
    // The same build as `build.rs`, which then hits the cache, runs while rustup installs.
    const core = command(b, &.{
        "zig",        "build",          "core",             "-Dintl=true",
        "-Dlib=node", "-Dcpu=baseline", "-Doptimize=Debug",
    });
    intl.step.dependOn(&core.step);
    b.step("test:rust:intl", "Run the Rust tests on the Node image with Intl").dependOn(&intl.step);
    build.step.dependOn(&install.step);
    const wasm = command(b, &.{ "node", "tests/sdk/rust.ts" });
    wasm.step.dependOn(&build.step);
    b.step("test:rust:wasm", "Run the Rust cell and private files on Wasm").dependOn(&wasm.step);
}

fn hosts(b: *Build, wasm_opt: []const u8, prebuilt: ?[]const u8, toolchain: *Step) void {
    const install = command(b, &.{ "pnpm", "install", "--frozen-lockfile" });
    install.setCwd(b.path(ts));
    // `pnpm build` runs `zig build ts-wasm` itself, which finds every image this graph built.
    const build = command(b, &.{ "pnpm", "build" });
    build.setCwd(b.path(ts));
    build.setEnvironmentVariable("ZIG", b.graph.zig_exe);
    build.setEnvironmentVariable("WASM_OPT", wasm_opt);
    if (prebuilt) |dir| build.setEnvironmentVariable("ZEMBED_CORE_WASM", dir);
    build.step.dependOn(&install.step);
    build.step.dependOn(&command(b, &.{ "node", ts ++ "/scripts/version.ts" }).step);
    for ([_][]const u8{ "install", "ts-wasm" }) |key| {
        build.step.dependOn(&b.top_level_steps.get(key).?.step);
    }

    const e2e = b.step("test:ts:e2e", "Check the TypeScript SDK, coverage and example");
    // Each library selects a different realm image at build configuration time.
    inline for (.{ "web", "node" }) |lib| {
        const library = command(b, &.{ b.graph.zig_exe, "build", "test-lib", "-Dlib=" ++ lib });
        library.addArgs(&.{ "-j2", "--error-style", "minimal" });
        library.addArg(b.fmt("-Dwasm-opt={s}", .{wasm_opt}));
        // The library's Wasm cell is then a cache hit instead of a second compile.
        library.step.dependOn(&b.top_level_steps.get("ts-wasm").?.step);
        e2e.dependOn(&library.step);
    }
    inline for (.{ "bench:files", "check", "check:types", "test:coverage", "example" }) |script| {
        // These tools print diagnostics on stdout, which expectExitCode discards.
        const run = b.addSystemCommand(&.{ "pnpm", script });
        run.step.name = "pnpm " ++ script;
        run.setCwd(b.path(ts));
        run.step.dependOn(&build.step);
        e2e.dependOn(&run.step);
    }
    const pack = command(b, &.{ "node", "tests/sdk/package.ts" });
    pack.step.dependOn(&build.step);
    b.step("test:ts:package", "Run examples from the npm tarball").dependOn(&pack.step);

    const parity = command(b, &.{ "node", "tests/sdk/parity.ts" });
    parity.step.dependOn(&build.step);
    parity.step.dependOn(&b.top_level_steps.get("sdk-parity").?.step);
    const driver = command(b, &.{ "cargo", "build", "--locked", "--example", "parity" });
    driver.step.dependOn(toolchain);
    parity.step.dependOn(&driver.step);
    b.step("test:sdk:conformance", "Check admission and snapshots across three SDKs").dependOn(&parity.step);
    const crash = command(b, &.{ "node", "tests/sdk/crash.ts" });
    crash.step.dependOn(&build.step);
    // The script builds a Rust example, so rustup must not install the toolchain beside it.
    crash.step.dependOn(toolchain);
    const cuts = b.step("test:crash", "Recover Code Mode calls, private edits and fetch hops across process kills");
    cuts.dependOn(&crash.step);
    const net_crash = command(b, &.{ "node", "tests/sdk/net-crash.ts" });
    net_crash.step.dependOn(&build.step);
    cuts.dependOn(&net_crash.step);
    const brain = command(b, &.{ "node", "--import", "./bindings/ts/scripts/resolve.ts", "tests/sdk/brain-crash.ts" });
    brain.step.dependOn(&build.step);
    cuts.dependOn(&brain.step);
    const recovery = command(b, &.{ "node", "tests/sdk/store.ts" });
    recovery.step.dependOn(&build.step);
    recovery.step.dependOn(&b.top_level_steps.get("sdk-store").?.step);
    const peer = command(b, &.{ "cargo", "build", "--locked", "--features", "sqlite", "--example", "store_parity" });
    peer.step.dependOn(toolchain);
    recovery.step.dependOn(&peer.step);
    cuts.dependOn(&recovery.step);

    const sim = b.step("test:sdk:simulation", "Simulate volumes, handoff and storage");
    const types = b.addSystemCommand(&.{ ts ++ "/node_modules/.bin/tsc", "-p", store });
    types.step.dependOn(&build.step);
    sim.dependOn(&types.step);
    inline for (.{
        "specs/core/002-volume/dst/worker.ts", "specs/core/004-handoff/dst/head.ts",
        store ++ "/run.ts",                    store ++ "/cells.ts",
        store ++ "/edit.ts",                   store ++ "/order.ts",
    }) |file| {
        const run = command(b, &.{ "node", file });
        run.step.dependOn(&build.step);
        sim.dependOn(&run.step);
    }
}

/// The programs whose kcov reports make up line coverage of `src`.
pub const Coverage = struct {
    suites: []const *Step.Compile = &.{},
    sim: ?*Step.Compile = null,
    jsmod: ?*Step.Compile = null,
    /// The merged report of a test262 run under kcov, unless shards supply theirs.
    test262: ?Build.LazyPath = null,
};

/// The Zig SDK suite runs once per image. Coverage merges it with the simulation, module
/// graphs and test262 under kcov, then checks one floor for `src/sdk` and one for `src`.
pub fn coverage(b: *Build, inputs: Coverage, check: *Step.Compile) void {
    const kcov = b.option([]const u8, "kcov", "kcov for test:zig:coverage") orelse "kcov";
    const sdk_min = b.option([]const u8, "coverage-sdk-min", "Line floor of src/sdk in percent");
    const src_min = b.option([]const u8, "coverage-src-min", "Line floor of src in percent");
    const shards = b.option([]const []const u8, "test262-coverage", "Merged test262 reports");
    const zig_report = b.option([]const u8, "zig-coverage", "The coverage-zig report to merge");
    const run = b.step("test:zig:sdk", "Run the Zig SDK suite on the default and Node images");
    // CI traces the Zig programs beside the test262 and shell shards, then merges every report.
    const traces = b.addSystemCommand(&.{ kcov, "--merge" });
    traces.has_side_effects = true;
    traces.expectExitCode(0);
    const zig = traces.addOutputDirectoryArg("zig");
    for (inputs.suites) |suite| {
        const plain = b.addRunArtifact(suite);
        plain.has_side_effects = true;
        run.dependOn(&plain.step);
        // Verify runs each image's suite in its own job, each under 5 minutes.
        const one = b.fmt("test:zig:{s}", .{suite.name});
        b.step(one, "Run the Zig SDK suite on one image").dependOn(&plain.step);
        traces.addDirectoryArg(traced(b, kcov, suite, &.{}));
    }
    // The gate seeds walk generated cells and every case of tests/js.
    if (inputs.sim) |sim| traces.addDirectoryArg(traced(b, kcov, sim, &.{ "0", "400" }));
    if (inputs.jsmod) |jsmod| {
        traces.addDirectoryArg(traced(b, kcov, jsmod, &.{"tests/js/modules.txt"}));
    }
    b.step("coverage-zig", "Trace the Zig SDK suites, simulation and module graphs under kcov")
        .dependOn(&b.addInstallDirectory(.{
        .source_dir = zig,
        .install_dir = .prefix,
        .install_subdir = "coverage/zig",
    }).step);
    const merge = b.addSystemCommand(&.{ kcov, "--merge" });
    merge.has_side_effects = true;
    merge.expectExitCode(0);
    const merged = merge.addOutputDirectoryArg("merged");
    if (zig_report) |dir| merge.addArg(dir) else merge.addDirectoryArg(zig);
    if (shards) |dirs| {
        for (dirs) |dir| merge.addArg(dir);
    } else if (inputs.test262) |dir| merge.addDirectoryArg(dir);
    const report = b.addRunArtifact(check);
    report.has_side_effects = true;
    report.expectExitCode(0);
    report.addDirectoryArg(merged.path(b, "kcov-merged"));
    report.addArg(b.fmt("src/sdk/={s}", .{sdk_min orelse "91"}));
    // The engine floor ratchets up from the measured 79.77%. Raise it as tests reach more of src.
    report.addArg(b.fmt("src/={s}", .{src_min orelse "79"}));
    b.step("test:zig:coverage", "Check Zig line coverage of src and src/sdk under kcov")
        .dependOn(&report.step);
}

// Run one program under kcov over `src`, excluding the tests beside its modules.
fn traced(
    b: *Build,
    kcov: []const u8,
    exe: *Step.Compile,
    args: []const []const u8,
) Build.LazyPath {
    const root = b.root.joinString(b.allocator, "src") catch @panic("OOM");
    const run = b.addSystemCommand(&.{
        kcov,
        b.fmt("--include-path={s}", .{root}),
        "--exclude-pattern=.test.zig,test_host.zig",
    });
    run.setCwd(b.path("."));
    run.has_side_effects = true;
    run.expectExitCode(0);
    const dir = run.addOutputDirectoryArg(exe.name);
    run.addArtifactArg(exe);
    run.addArgs(args);
    return dir;
}

pub fn simulation(b: *Build, exe: *Step.Compile, gate: *Step) void {
    // Read HEAD at execution time. Zig caches the graph across commits.
    const seed = command(b, &.{
        "node", "-e",
        \\const sha = require('node:child_process').execSync('git rev-parse HEAD').toString()
        \\process.stdout.write(String(parseInt(sha.slice(0, 8), 16)))
    });
    seed.step.name = "derive simulation seed from HEAD";
    const run = b.addRunArtifact(exe);
    run.addFileContentArg(seed.captureStdOut(.{}));
    run.addArg("200");
    run.has_side_effects = true;
    run.expectExitCode(0);
    const sim = b.step("test:zig:simulation", "Simulate gate and commit seeds");
    sim.dependOn(gate);
    sim.dependOn(&run.step);
}

fn fetch(b: *Build, name: []const u8) *Step {
    b.dependOnFileContents(b.path("oracle.lock"));
    const path = b.root.joinString(b.allocator, "oracle.lock") catch @panic("OOM");
    const lock = std.Io.Dir.cwd().readFileAlloc(
        b.graph.io,
        path,
        b.allocator,
        .limited(64 << 10),
    ) catch |err| std.debug.panic("oracle.lock: {t}", .{err});
    var lines = std.mem.tokenizeScalar(u8, lock, '\n');
    while (lines.next()) |line| {
        var row = std.mem.tokenizeAny(u8, line, " \t");
        if (!std.mem.eql(u8, row.next() orelse continue, name)) continue;
        const dir = b.fmt("{s}/{s}", .{ oracles, name });
        const init = command(b, &.{ "git", "init", "-q", dir });
        const url = row.next().?;
        const revision = row.next().?;
        const get = command(b, &.{ "git", "-C", dir, "fetch", "-q", "--depth=1", url, revision });
        get.step.dependOn(&init.step);
        return &get.step;
    }
    std.debug.panic("missing {s} in oracle.lock", .{name});
}

pub fn typescript(
    b: *Build,
    cell: *Step.Compile,
    plain: Build.LazyPath,
    typed: Build.LazyPath,
    pairs: *Step.Compile,
    hosts_step: *Step,
) void {
    const compiler = b.step("test:ts:conformance", "Compare pinned compilers and measure latency");
    compiler.dependOn(&b.top_level_steps.get("type-latency").?.step);
    const npm = command(b, &.{
        "npm", "install", "--prefix", oracles, "--ignore-scripts", "typescript@6.0.3",
    });
    const dir = b.option([]const u8, "type-oracles", "Directory with djs and ibex checkouts");
    const seed = b.option([]const u8, "type-seed", "First TypeScript seed") orelse "0";
    const count = b.option([]const u8, "type-count", "TypeScript cells to compare");
    // The offline host check needs neither upstream sources nor the TypeScript printer.
    for ([_]bool{ false, true }) |upstream| {
        const cells = command(b, &.{ "node", "--no-warnings", "tests/migration/typescript.mjs" });
        cells.addArtifactArg(cell);
        cells.addFileArg(plain);
        cells.addFileArg(typed);
        const parity = command(b, &.{ "node", "--no-warnings", "tests/migration/parity.mjs" });
        parity.addArtifactArg(pairs);
        parity.addArg(seed);
        parity.addArg(count orelse if (upstream) "16384" else "4096");
        if (!upstream) {
            if (dir) |path| cells.addArg(path);
            hosts_step.dependOn(&cells.step);
            b.step("typescript", "Check typed cells on native and Wasm").dependOn(&cells.step);
            b.step("type-parity", "Compare typed cells with tsc").dependOn(&parity.step);
            continue;
        }
        cells.addArg(dir orelse oracles);
        if (dir == null) {
            cells.step.dependOn(fetch(b, "djs"));
            cells.step.dependOn(fetch(b, "ibex"));
        }
        for ([_]*Step.Run{ cells, parity }) |run| {
            run.step.dependOn(&npm.step);
            run.setEnvironmentVariable("NODE_PATH", oracles ++ "/node_modules");
            compiler.dependOn(&run.step);
        }
    }
}

/// Returns test:js's merged kcov report when `-Dtest262-kcov` runs its workers under kcov.
pub fn javascript(b: *Build, exe: *Step.Compile) ?Build.LazyPath {
    const path = b.option([]const u8, "test262", "Path to the pinned test262 checkout");
    const all = b.option(bool, "test262-all", "Include tests outside djs's active set") orelse false;
    const update = b.option(bool, "test262-update", "Rewrite the test262 failure list") orelse false;
    const only = b.option([]const u8, "test262-only", "Run one test262 path prefix");
    const shard = b.option([]const u8, "test262-shard", "Run part I of N of test262, as I/N");
    const kcov = b.option(bool, "test262-kcov", "Run test262 workers under kcov") orelse false;
    var report: ?Build.LazyPath = null;
    const local = b.step("test262", "Run test262 from a local checkout");
    const js = b.step("test:js", "Run JavaScript conformance against pinned test262");
    for ([_][]const u8{ "upstream", "pin", "apply" }) |mode| {
        const pin = b.addRunArtifact(exe);
        pin.setCwd(b.path("."));
        pin.has_side_effects = true;
        pin.expectExitCode(0);
        pin.addArg(b.fmt("--{s}", .{mode}));
        if (std.mem.eql(u8, mode, "pin")) pin.addArg(path orelse "vendor/test262");
        pin.addPassthruArgs();
        const name = b.fmt("test262-{s}", .{mode});
        b.step(name, "Compare, record or apply the Test262 pin").dependOn(&pin.step);
    }
    for ([_]*Step{ local, js }) |parent| {
        const run = b.addRunArtifact(exe);
        run.setCwd(b.path("."));
        run.has_side_effects = true;
        run.expectExitCode(0);
        const dir = oracles ++ "/test262";
        if (parent == js and path == null) {
            const checkout = command(b, &.{ "git", "-C", dir, "checkout", "-q", "FETCH_HEAD" });
            checkout.step.dependOn(fetch(b, "test262"));
            run.step.dependOn(&checkout.step);
        }
        run.addArg(path orelse if (parent == js) dir else "vendor/test262");
        run.addArg("tests/test262/zembed-failures.txt");
        if (all) run.addArg("--all");
        if (update) run.addArg("--update");
        if (only) |prefix| run.addArgs(&.{ "--only", prefix });
        if (shard) |part| run.addArgs(&.{ "--shard", part });
        if (kcov and parent == js) {
            run.addArg("--kcov");
            const merged = run.addOutputDirectoryArg("test262-kcov").path(b, "all");
            // CI uploads each shard's report for the coverage job to merge.
            const install = b.addInstallDirectory(.{
                .source_dir = merged,
                .install_dir = .prefix,
                .install_subdir = "coverage/test262",
            });
            parent.dependOn(&install.step);
            report = merged;
        }
        parent.dependOn(&run.step);
    }
    return report;
}
