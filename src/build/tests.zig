//! The Verify matrix selects leaves of one graph. A local run shares their prerequisites.
const std = @import("std");
const Build = std.Build;
const Step = Build.Step;
const ts = "bindings/ts";
const store = "specs/core/005-store/dst";
const oracles = ".zig-cache/oracles";

pub fn groups(b: *Build, wasm_opt: []const u8) void {
    // Let rustup install the pinned toolchain once before parallel Cargo commands start.
    const toolchain = command(b, &.{ "rustc", "--version" });
    rust(b, &toolchain.step);
    hosts(b, wasm_opt, &toolchain.step);
    group(b, "test:zig:checks", "Compile tools and check examples, style and laws", &.{
        "check-tools", "examples", "tidy", "trace",
    });
    group(b, "test:zig:e2e", "Run corpora and recorded cells", &.{ "test-native", "jsdiff" });
    group(b, "test:zig:wasm", "Check migration and sizes", &.{ "test-hosts", "wasm", "budget" });
    group(b, "test:zig", "Run the Zig suites", &.{
        "test:zig:checks", "test:zig:e2e", "test:zig:wasm", "test:zig:simulation",
    });
    group(b, "test:rust", "Run the Rust suites", &.{ "test:rust:e2e", "test:rust:wasm" });
    group(b, "test:ts", "Run the TypeScript suites", &.{
        "test:ts:e2e", "test:ts:package", "test:ts:conformance",
    });
    group(b, "test:sdk", "Run the SDK suites against one host build", &.{
        "test:ts:e2e", "test:ts:package",     "test:sdk:conformance",
        "test:crash",  "test:sdk:simulation",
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
        "test:zig", "test:rust", "test:sdk", "test:ts:conformance", "test:js",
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
    native.dependOn(&command(b, &.{
        "cargo", "test", "--locked", "--all-targets", "--features", "node",
    }).step);

    const target = "wasm32-unknown-unknown";
    const install = command(b, &.{ "rustup", "target", "add", target });
    install.step.dependOn(toolchain);
    const build = command(b, &.{
        "cargo", "build", "--locked", "--release", "--target", target,
    });
    for ([_][]const u8{ "cell", "files", "fork", "jobs", "mounts", "network", "store" }) |name| {
        native.dependOn(&command(b, &.{ "cargo", "run", "--locked", "--example", name }).step);
        build.addArgs(&.{ "--example", name });
    }
    build.addArgs(&.{ "--example", "recovery" });
    for (native.dependencies.items) |check| check.dependOn(toolchain);
    build.step.dependOn(&install.step);
    const wasm = command(b, &.{ "node", "tests/sdk/rust.ts" });
    wasm.step.dependOn(&build.step);
    b.step("test:rust:wasm", "Run the Rust examples on Wasm").dependOn(&wasm.step);
}

fn hosts(b: *Build, wasm_opt: []const u8, toolchain: *Step) void {
    const install = command(b, &.{ "pnpm", "install", "--frozen-lockfile" });
    install.setCwd(b.path(ts));
    const build = command(b, &.{ "pnpm", "build" });
    build.setCwd(b.path(ts));
    build.step.dependOn(&install.step);
    build.step.dependOn(&command(b, &.{ "node", ts ++ "/scripts/version.ts" }).step);
    for ([_][]const u8{ "install", "wasm", "wasm-ts" }) |key| {
        build.step.dependOn(&b.top_level_steps.get(key).?.step);
    }
    // Each library selects a different realm image at build configuration time.
    inline for (.{ "web", "node" }) |lib| {
        const image = command(b, &.{
            b.graph.zig_exe, "build", "wasm", "wasm-ts", "test-lib", "-Dlib=" ++ lib,
        });
        image.addArgs(&.{ "-j2", "-p", "zig-out/" ++ lib, "--error-style", "minimal" });
        image.addArg(b.fmt("-Dwasm-opt={s}", .{wasm_opt}));
        build.step.dependOn(&image.step);
    }

    const e2e = b.step("test:ts:e2e", "Check the TypeScript SDK, coverage and example");
    inline for (.{ "check", "check:types", "test:coverage", "example" }) |script| {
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
    const driver = command(b, &.{ "cargo", "build", "--locked", "--example", "parity", "--example", "files", "--example", "fork", "--example", "jobs" });
    driver.addArgs(&.{ "--example", "recovery", "--example", "mounts", "--example", "mount_transfer", "--example", "shell_transfer" });
    const durable = command(b, &.{ "node", "specs/core/009-recovery/dst/transfer.ts" });
    durable.step.dependOn(&build.step);
    durable.step.dependOn(&driver.step);
    durable.step.dependOn(&b.top_level_steps.get("example-recovery").?.step);
    parity.step.dependOn(&durable.step);
    driver.step.dependOn(toolchain);
    parity.step.dependOn(&driver.step);
    parity.step.dependOn(&b.top_level_steps.get("jobs-example").?.step);
    const conformance = b.step("test:sdk:conformance", "Compare files and snapshots across three SDKs");
    conformance.dependOn(&parity.step);
    const files = command(b, &.{
        "node", "specs/core/003-files/dst/parity.ts", "zig-out/bin/example-files", "target/debug/examples/files",
    });
    files.step.dependOn(&parity.step);
    conformance.dependOn(&files.step);

    const sdk = b.modules.get("sdk").?;
    const executable = b.addExecutable(.{
        .name = "sdk-authority",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/sdk/authority.zig"),
            .target = sdk.resolved_target,
            .optimize = sdk.optimize,
            .imports = &.{.{ .name = "sdk", .module = sdk }},
        }),
    });
    b.step("sdk-authority", "Install the Zig authority host").dependOn(
        &b.addInstallArtifact(executable, .{}).step,
    );
    const authority = command(b, &.{ "node", "tests/sdk/authority.ts" });
    authority.step.dependOn(&build.step);
    const zig_host = command(b, &.{
        b.graph.zig_exe, "build", "sdk-authority", "-Dlib=node", "-p", "zig-out/node",
    });
    const rust_host = command(b, &.{
        "cargo", "build", "--locked", "--features", "node", "--example", "authority",
    });
    rust_host.step.dependOn(toolchain);
    authority.step.dependOn(&zig_host.step);
    authority.step.dependOn(&rust_host.step);
    b.step("test:sdk:authority", "Check scope and restore grants").dependOn(&authority.step);
    conformance.dependOn(&authority.step);
    const mounts = command(b, &.{ "node", "tests/sdk/mounts.ts" });
    mounts.step.dependOn(&build.step);
    mounts.step.dependOn(&driver.step);
    mounts.step.dependOn(&b.top_level_steps.get("mounts").?.step);
    const takeover = command(b, &.{
        "node", "--import", "./bindings/ts/scripts/resolve.ts", "tests/sdk/mount-transfer.ts",
    });
    takeover.step.dependOn(&mounts.step);
    takeover.step.dependOn(&b.top_level_steps.get("mount-transfer").?.step);
    conformance.dependOn(&takeover.step);
    const shell_transfer = command(b, &.{
        "node", "--import", "./bindings/ts/scripts/resolve.ts", "tests/sdk/shell-transfer.ts",
    });
    shell_transfer.step.dependOn(&build.step);
    shell_transfer.step.dependOn(&driver.step);
    shell_transfer.step.dependOn(&b.top_level_steps.get("shell-transfer").?.step);
    conformance.dependOn(&shell_transfer.step);
    const crash = command(b, &.{ "node", "tests/sdk/crash.ts" });
    crash.step.dependOn(&build.step);
    const crashes = b.step("test:crash", "Check Code Mode recovery and private file isolation");
    crashes.dependOn(&crash.step);
    const recovery = command(b, &.{ "node", "tests/sdk/store.ts" });
    recovery.step.dependOn(&build.step);
    recovery.step.dependOn(&b.top_level_steps.get("sdk-store").?.step);
    const peer = command(b, &.{ "cargo", "build", "--locked", "--features", "sqlite", "--example", "store_parity" });
    peer.step.dependOn(toolchain);
    recovery.step.dependOn(&peer.step);
    crashes.dependOn(&recovery.step);
    const isolation = command(b, &.{
        "node", "--import", "./bindings/ts/scripts/resolve.ts", "specs/core/003-files/dst/crash.ts",
    });
    isolation.step.dependOn(&build.step);
    crashes.dependOn(&isolation.step);

    const transfer = command(b, &.{ "node", "tests/sdk/transfer.ts" });
    transfer.step.dependOn(&build.step);
    transfer.step.dependOn(&driver.step);
    transfer.step.dependOn(&b.top_level_steps.get("example-recovery").?.step);
    for ([_][]const u8{ "transfer", "transfer-worker" }) |name| {
        const host = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/sdk/{s}.zig", .{name})),
            .target = sdk.resolved_target,
            .optimize = sdk.optimize,
            .imports = &.{.{ .name = "sdk", .module = sdk }},
        }) });
        transfer.step.dependOn(&b.addInstallArtifact(host, .{}).step);
    }
    const rust_transfer = command(b, &.{
        "cargo",                              "build",        "--locked", "--release", "--manifest-path",
        "tests/sdk/transfer-rust/Cargo.toml", "--target-dir", "target",
    });
    rust_transfer.step.dependOn(toolchain);
    transfer.step.dependOn(&rust_transfer.step);
    b.step("test:sdk:transfer", "Recover pending calls across SDKs").dependOn(&transfer.step);
    crashes.dependOn(&transfer.step);
    const network = command(b, &.{ "node", "--import", "./bindings/ts/scripts/resolve.ts", "tests/network/crash.ts" });
    network.step.dependOn(&build.step);
    crashes.dependOn(&network.step);

    const hops = command(b, &.{ "node", "--import", "./bindings/ts/scripts/resolve.ts", "tests/network/native.mjs" });
    hops.step.dependOn(&build.step);
    for ([_][]const u8{ "native", "sqlite" }) |name| {
        const host = b.addExecutable(.{ .name = b.fmt("network-{s}", .{name}), .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/network/{s}.zig", .{name})),
            .target = sdk.resolved_target,
            .optimize = sdk.optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "sdk", .module = sdk }},
        }) });
        host.root_module.linkSystemLibrary("sqlite3", .{});
        hops.step.dependOn(&b.addInstallArtifact(host, .{}).step);
    }
    const rust_hops = command(b, &.{ "cargo", "build", "--locked", "--features", "sqlite", "--example", "network_native" });
    rust_hops.step.dependOn(toolchain);
    hops.step.dependOn(&rust_hops.step);
    b.step("test:sdk:network", "Replay network replies across SDKs").dependOn(&hops.step);
    crashes.dependOn(&hops.step);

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

pub fn javascript(b: *Build, exe: *Step.Compile) void {
    const path = b.option([]const u8, "test262", "Path to the pinned test262 checkout");
    const all = b.option(bool, "test262-all", "Include tests outside djs's active set") orelse false;
    const update = b.option(bool, "test262-update", "Rewrite the test262 failure list") orelse false;
    const only = b.option([]const u8, "test262-only", "Run one test262 path prefix");
    const shard = b.option([]const u8, "test262-shard", "Run part I of N of test262, as I/N");
    const local = b.step("test262", "Run test262 from a local checkout");
    const js = b.step("test:js", "Run JavaScript conformance against pinned test262");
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
        parent.dependOn(&run.step);
    }
}
