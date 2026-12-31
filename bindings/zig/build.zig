//! The Zig SDK over Zembed's C library. `add` makes the module `sdk`, which links the library
//! that the release published for the target and image, or a local one that `library` or
//! `libraries` names.
const std = @import("std");
const Build = std.Build;

/// A tsconfig `lib` name, which selects the image that the library links.
pub const Library = enum { esnext, node, web };

/// The image of a library: its globals, and the Intl formatter with every locale.
pub const Image = struct { lib: Library = .esnext, intl: bool = false };

pub const Options = struct {
    target: Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    image: Image = .{},
    /// A library file to link in place of the release's, such as one built from a checkout.
    library: ?Build.LazyPath = null,
    /// A directory to take the libraries from, for offline builds and several targets. It holds
    /// each as `zembedcore-TARGET-IMAGE.a`, or `.lib` for Windows.
    libraries: ?Build.LazyPath = null,
    /// Link the system's SQLite, for a `library` built with it. No released library is.
    sqlite: bool = false,
};

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const options = arguments(b, target, optimize);
    const sdk = add(b, "", options);
    // A dependent builds the module alone. The checkout also runs the suite and the examples.
    if (b.pkg_hash.len != 0) return;
    suite(b, sdk, options);
    examples(b, sdk, options);
}

// The data of the Intl tests lives with the engine that owns it, outside this package.
fn suite(b: *Build, sdk: *Build.Module, options: Options) void {
    const tests = b.addTest(.{
        .name = "sdk",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/root.test.zig"),
            .target = options.target,
            .optimize = options.optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "sdk", .module = sdk }},
        }),
        .filters = b.option([]const []const u8, "filter", "Run only the tests whose name holds this text") orelse &.{},
    });
    const config = b.addOptions();
    config.addOption(bool, "node", options.image.lib == .node);
    config.addOption(bool, "intl", options.image.intl);
    tests.root_module.addOptions("config", config);
    tests.root_module.addAnonymousImport("intl_de", .{ .root_source_file = b.path("../../src/lib/intl/locales/de.js") });
    tests.root_module.addAnonymousImport("intl_parity", .{ .root_source_file = b.path("../../tests/intl/parity.jsonl") });
    tests.root_module.addAnonymousImport("intl_departures", .{ .root_source_file = b.path("../../tests/intl/departures.txt") });
    tests.root_module.addAnonymousImport("intl_locales", .{ .root_source_file = locales(b) });
    b.step("check", "Compile the suite").dependOn(&tests.step);
    const run = b.addRunArtifact(tests);
    b.step("test", "Run the SDK's suite on the library").dependOn(&run.step);
    b.step("install-test", "Install the suite's program").dependOn(&b.addInstallArtifact(tests, .{}).step);
}

// Every locale file as `intl_locales.all`, by tag, as a host supplies them.
fn locales(b: *Build) Build.LazyPath {
    const files = b.addWriteFiles();
    var source: std.ArrayList(u8) = .empty;
    source.appendSlice(b.allocator, "pub const all = .{\n") catch @panic("OOM");
    // The tags of src/intl/tags.zig.
    var tags = std.mem.tokenizeAny(u8,
        \\ar ar-EG bn ca cs da de de-AT de-CH de-LI el en en-AU en-CA en-CH en-GB en-IN es
        \\es-419 es-MX fa fa-AF fi fil fr fr-BE fr-CA fr-CH he hi hu id it it-CH ja ko ms nb
        \\nl nl-BE no pl pt pt-PT ro ru sr sr-Latn sv sw ta th tr uk ur vi zh zh-HK zh-Hant
    , " \n");
    while (tags.next()) |tag| {
        _ = files.addCopyFile(b.path(b.fmt("../../src/intl/data/{s}.zint", .{tag})), b.fmt("{s}.zint", .{tag}));
        source.print(b.allocator, "    .{{ \"{s}\", @embedFile(\"{s}.zint\") }},\n", .{ tag, tag }) catch @panic("OOM");
    }
    source.appendSlice(b.allocator, "};\n") catch @panic("OOM");
    return files.add("locales.zig", source.items);
}

// The programs of examples/ that use the SDK alone. `cell`, `evaluate` and `image` drive the
// engine's own modules, which no library exports.
fn examples(b: *Build, sdk: *Build.Module, options: Options) void {
    const step = b.step("examples", "Build and run each example on the library");
    for ([_][]const u8{
        "budget", "checkout", "checkpoint", "declarations", "deterministic", "files",  "hands",   "hello",
        "images", "inputs",   "inspect",    "live",         "locales",       "loop",   "network", "os",
        "pandas", "persist",  "python",     "replay",       "sdk",           "search", "shell",   "shipping",
        "store",  "tools",    "upgrade",
    }) |name| {
        // Its scopes hold 8 MiB, less than a realm with Intl takes.
        if (options.image.intl and std.mem.eql(u8, name, "os")) continue;
        const program = b.addExecutable(.{ .name = b.fmt("example-{s}", .{name}), .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("../../examples/{s}.zig", .{name})),
            .target = options.target,
            .optimize = options.optimize,
            .imports = &.{.{ .name = "sdk", .module = sdk }},
        }) });
        const run = b.addRunArtifact(program);
        // `locales` reads a locale file of the repository.
        run.setCwd(b.path("../.."));
        step.dependOn(&run.step);
    }
}

/// Reads the image and library from the command line, or from a dependent's `b.dependency`.
pub fn arguments(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) Options {
    const lib = b.option(Library, "lib", "The image: esnext, web or node (default esnext)") orelse .esnext;
    const intl = b.option(bool, "intl", "Link the image with Intl and every locale") orelse false;
    return .{
        .target = target,
        .optimize = optimize,
        .image = .{ .lib = lib, .intl = intl },
        .library = b.option(Build.LazyPath, "library", "Link this C library in place of the release's"),
        .libraries = b.option(Build.LazyPath, "libraries", "Take the C libraries of each target and image from this directory"),
        .sqlite = b.option(bool, "sqlite", "Link the system's SQLite, for a library built with it") orelse false,
    };
}

/// Adds the module `sdk` to `b`, whose build root holds this directory at `dir`, such as
/// `bindings/zig/`.
pub fn add(b: *Build, comptime dir: []const u8, options: Options) *Build.Module {
    const header = b.addTranslateC(.{
        .root_source_file = b.path(dir ++ "include/zembed.h"),
        .target = options.target,
        .optimize = options.optimize,
        .link_libc = true,
    });
    const sdk = b.addModule("sdk", .{
        .root_source_file = b.path(dir ++ "src/root.zig"),
        .target = options.target,
        .optimize = options.optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = header.createModule() }},
    });
    link(b, sdk, options);
    return sdk;
}

fn link(b: *Build, sdk: *Build.Module, options: Options) void {
    if (options.sqlite) sdk.linkSystemLibrary("sqlite3", .{});
    if (options.library) |library| return sdk.addObjectFile(library);
    const name = b.fmt("zembedcore-{s}-{t}{s}", .{
        triple(options.target.result),
        options.image.lib,
        if (options.image.intl) "-intl" else "",
    });
    const windows = options.target.result.os.tag == .windows;
    if (options.libraries) |libraries|
        return sdk.addObjectFile(libraries.path(b, b.fmt("{s}{s}", .{ name, if (windows) ".lib" else ".a" })));
    for (b.available_deps) |dep| {
        if (std.mem.eql(u8, dep[0], name)) break;
    } else {
        // A module cannot fail alone, so the missing file does when a program links it.
        const missing = b.addFail(b.fmt("no release library {s} is pinned: pass -Dlibrary or -Dlibraries, or build a tagged release for a target it ships", .{name}));
        const absent = b.addWriteFiles();
        absent.step.dependOn(&missing.step);
        return sdk.addObjectFile(absent.add("missing.a", ""));
    }
    // Null while the build runner still has to fetch the archive, after which it runs again.
    const core = b.lazyDependency(name, .{}) orelse return;
    sdk.addObjectFile(core.path(if (windows) "zembedcore.lib" else "libzembedcore.a"));
}

// The release's name for a target, which is Rust's, as the crate links the same files.
fn triple(target: std.Target) []const u8 {
    const x64 = target.cpu.arch == .x86_64;
    return switch (target.os.tag) {
        .linux => if (target.abi.isMusl())
            (if (x64) "x86_64-unknown-linux-musl" else "aarch64-unknown-linux-musl")
        else
            (if (x64) "x86_64-unknown-linux-gnu" else "aarch64-unknown-linux-gnu"),
        .macos => if (x64) "x86_64-apple-darwin" else "aarch64-apple-darwin",
        .windows => if (x64) "x86_64-pc-windows-msvc" else "aarch64-pc-windows-msvc",
        else => @tagName(target.os.tag),
    };
}
