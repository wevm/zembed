//! The C half of the bridge between Blood's Python and C extensions, as one archive that Blood links.
//! `apply.sh` beside this file runs it:
//!
//! zig build --build-file blood/tools/pyext/build.zig -Droot=REPOSITORY -Dpy-ext=DIR [--prefix OUT]
//! zig build --build-file blood/tools/pyext/build.zig -Droot=REPOSITORY test
//!
//! The archive holds each extension directory in DIR, the C runtime under them and a registry of their
//! PyInit functions. For wasm the runtime is an archive of its own, whose members a link takes as it
//! needs them. `test` runs the runtime's own program and takes no DIR.
//!
//! An extension directory is named by its dotted module name. It holds optional `sources`,
//! `defines`, `includes` and `flags` files, one entry per line. Without `sources` it compiles
//! each C and C++ file at its top level. A directory whose name holds a `-`, such as
//! `lib-pandas`, is no module name: it is a library of helper code that extensions link, with
//! no registry entry.
//!
//! A wasm build compiles each extension source twice: `arity.zig` reads the first
//! object and writes a source that appends the table of its address-taken functions. A native
//! build compiles every C and C++ unit to its own object, and `prefix.zig` prefixes
//! each symbol they define, so the host's libc, libc++ and compiler-rt never meet them.
const std = @import("std");
const Build = std.Build;
const LazyPath = Build.LazyPath;

const rt = "src/python/capi/rt";
const prefix = "zembedrt_";
/// Lists the musl sources in Zig's tree that the runtime compiles, relative to `lib/libc/musl`.
const musl_sources = rt ++ "/musl.txt";
/// Lists the libc++, libc++abi, libunwind and wasi-libc sources in Zig's tree, relative to `lib`.
/// A path that names wasm compiles only for wasm.
const lib_sources = rt ++ "/cxx.txt";
/// The bridge's shared C sources in `src/python/capi/c`, an unnamed unit beside the extensions.
const bridge_sources = [_][]const u8{
    "buffer.c", "capsule.c", "cython.c",  "datetime.c", "derived.c", "guard.c", "layout.c",
    "spec.c",   "statics.c", "varargs.c",
};
const rt_sources = [_][]const u8{
    "arity.c", "cxx.c", "libc.c", "setjmp.c", "stdio.c", "stdlib.c", "string.c",
};
/// The musl directories the musl sources and their sibling headers live in.
const musl_dirs = [_][]const u8{ "stdio", "stdlib", "string", "multibyte", "time", "math" };
const musl_internal = [_][]const u8{
    "floatscan.c", "floatscan.h", "intscan.c", "intscan.h", "shgetc.c", "shgetc.h", "libm.h",
};
const wasm_cpu = "-mcpu=generic+exception_handling+bulk_memory+nontrapping_fptoint+" ++
    "sign_ext+mutable_globals";
/// The host's platform macros, which native objects drop so they take the paths wasm takes
/// and never include a header the runtime lacks.
const platform_macros = [_][]const u8{
    "-U__linux__",
    "-U__linux",
    "-Ulinux",
    "-U__gnu_linux__",
    "-U__unix__",
    "-U__unix",
    "-Uunix",
    "-U__APPLE__",
    "-U__MACH__",
    "-U__ENVIRONMENT_MAC_OS_X_VERSION_MIN_REQUIRED__",
    "-U__ENVIRONMENT_IPHONE_OS_VERSION_MIN_REQUIRED__",
    "-U__ENVIRONMENT_OS_VERSION_MIN_REQUIRED__",
};

/// One unit of C or C++ code: its files under a root, and the flags they share beside the
/// runtime's. A named unit is an extension module that the registry lists.
const Unit = struct {
    name: ?[]const u8 = null,
    root: LazyPath,
    files: []const []const u8,
    flags: []const []const u8 = &.{},
};

/// A list of strings in the build's arena, which panics only when memory runs out.
const Strings = struct {
    b: *Build,
    list: std.ArrayList([]const u8) = .empty,

    fn add(s: *Strings, item: []const u8) void {
        s.list.append(s.b.allocator, item) catch @panic("OOM");
    }

    fn addAll(s: *Strings, items: []const []const u8) void {
        s.list.appendSlice(s.b.allocator, items) catch @panic("OOM");
    }

    fn sorted(s: *Strings) []const []const u8 {
        std.mem.sortUnstable([]const u8, s.list.items, {}, lessThan);
        return s.list.items;
    }
};

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    _ = b.option([]const u8, "root", "The repository's folder") orelse
        return b.default_step.dependOn(&b.addFail("-Droot names the repository's folder").step);
    tests(b);
    const dir = b.option([]const u8, "py-ext", "The folder of the C extension directories") orelse
        return b.default_step.dependOn(&b.addFail("-Dpy-ext names a folder of C extensions").step);

    const archive = b.addLibrary(.{ .name = "pyext", .root_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .pic = true,
    }) });
    linkDir(b, archive.root_module, dir);
    archive.bundle_compiler_rt = false;
    b.installArtifact(archive);
    for (archive.root_module.link_objects.items) |item| switch (item) {
        .other_step => |runtime| {
            runtime.bundle_compiler_rt = true;
            b.installArtifact(runtime);
        },
        else => {},
    };
}

/// Links the extensions in `dir`, the bridge's shared C sources and the C runtime into `module`.
fn linkDir(b: *Build, module: *Build.Module, dir: []const u8) void {
    const found = extensions(b, dir);
    const units = b.allocator.alloc(Unit, found.len + 1) catch @panic("OOM");
    units[0] = .{
        .root = at(b, "src/python/capi/c"),
        .files = &bridge_sources,
        .flags = &.{ "-std=c11", "-fno-strict-aliasing", "-fwrapv" },
    };
    @memcpy(units[1..], found);
    linkUnits(b, module, units);
}

/// Links `units`, the C runtime and their registry into `module`.
fn linkUnits(b: *Build, module: *Build.Module, units: []const Unit) void {
    const target = module.resolved_target.?;
    const wasm = target.result.cpu.arch.isWasm();
    var objects: std.ArrayList(LazyPath) = .empty;
    var tables: u32 = 0;
    for (units) |unit| {
        const c = concat(b, &.{ cFlags(b, target, &.{}), extensionFlags(b), unit.flags });
        const cxx_std = cxxFlags(b, target, &.{"-std=c++17"});
        const cxx = concat(b, &.{ cxx_std, extensionFlags(b), unit.flags });
        for (unit.files) |file| {
            const flags = if (isCxx(file)) cxx else c;
            const source = unit.root.path(b, file);
            const base = std.fs.path.basename(file);
            const unit_source = if (wasm)
                arityWrapper(b, module, source, base, flags, tables)
            else
                source;
            if (wasm) tables += 1;
            objects.append(b.allocator, object(b, module, unit_source, flags)) catch @panic("OOM");
        }
    }
    const registry_flags = cFlags(b, target, &.{ "-I", fromRoot(b, rt) });
    const registry = registrySource(b, units, if (wasm) tables else null);
    objects.append(b.allocator, object(b, module, registry, registry_flags)) catch @panic("OOM");
    if (wasm) {
        for (objects.items) |item| module.addObjectFile(item);
        return module.linkLibrary(runtimeLibrary(b, module));
    }
    runtimeObjects(b, module, target, &objects);
    const rename = b.addRunArtifact(tool(b, "prefix"));
    rename.addArg(prefix);
    for (objects.items, 0..) |input, i| {
        rename.addFileArg(input);
        module.addObjectFile(rename.addOutputFileArg(b.fmt("{d}.o", .{i})));
    }
}

fn concat(b: *Build, parts: []const []const []const u8) []const []const u8 {
    return std.mem.concat(b.allocator, []const u8, parts) catch @panic("OOM");
}

/// Returns the extension units in `dir`, one per directory, in name order.
fn extensions(b: *Build, dir: []const u8) []const Unit {
    const listing = list(b, dir);
    const units = b.allocator.alloc(Unit, listing.dirs.len) catch @panic("OOM");
    for (listing.dirs, units) |name, *unit| {
        unit.* = extension(b, b.pathJoin(&.{ dir, name }), name);
    }
    return units;
}

/// Reads one extension directory: its sources, and its flags with the PyInit rename. A
/// library takes neither the rename nor its subdirectories as include paths.
fn extension(b: *Build, dir: []const u8, name: []const u8) Unit {
    const library = std.mem.indexOfScalar(u8, name, '-') != null;
    const last = if (std.mem.lastIndexOfScalar(u8, name, '.')) |dot| name[dot + 1 ..] else name;
    var flags: Strings = .{ .b = b };
    if (!library) flags.add(b.fmt("-DPyInit_{s}={s}", .{ last, initName(b, name) }));
    flags.addAll(&.{ "-I", dir });
    const listing = list(b, dir);
    if (!library) {
        for (listing.dirs) |sub| flags.addAll(&.{ "-I", b.pathJoin(&.{ dir, sub }) });
    }
    for (lines(b, dir, "includes")) |line| flags.addAll(&.{ "-I", resolved(b, dir, line) });
    for (lines(b, dir, "defines")) |line| flags.add(b.fmt("-D{s}", .{line}));
    flags.addAll(lines(b, dir, "flags"));
    const listed = lines(b, dir, "sources");
    return .{
        .name = if (library) null else name,
        .root = .{ .cwd_relative = dir },
        .files = if (listed.len != 0) listed else listing.sources,
        .flags = flags.list.items,
    };
}

/// Returns `dir/sub` with its links and `..` resolved, as the file system resolves them. A
/// compiler's dependency file names an include beside a linked directory, and the build
/// reads such a name without the link, so a `..` past the link would name another file.
fn resolved(b: *Build, dir: []const u8, sub: []const u8) []const u8 {
    const path = b.pathJoin(&.{ dir, sub });
    const cwd = std.Io.Dir.cwd();
    return cwd.realPathFileAlloc(b.graph.io, path, b.allocator) catch path;
}

const Listing = struct {
    dirs: []const []const u8,
    files: []const []const u8,
    sources: []const []const u8,
};

/// Returns the subdirectories, the files and the C and C++ files at the top of `dir`, each
/// sorted. A symbolic
/// link counts as a directory, so a DIR of links selects extensions from another tree.
fn list(b: *Build, dir: []const u8) Listing {
    const io = b.graph.io;
    b.dependOnDirectoryMetadata(.{ .cwd_relative = dir });
    var handle = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch |err|
        std.debug.panic("{s}: {t}", .{ dir, err });
    defer handle.close(io);
    var dirs: Strings = .{ .b = b };
    var files: Strings = .{ .b = b };
    var sources: Strings = .{ .b = b };
    var it = handle.iterate();
    while (it.next(io) catch |err| std.debug.panic("{s}: {t}", .{ dir, err })) |entry| {
        const name = b.dupe(entry.name);
        if (entry.kind == .directory or entry.kind == .sym_link) dirs.add(name);
        if (entry.kind == .file) files.add(name);
        const source = std.mem.endsWith(u8, name, ".c") or isCxx(name);
        if (entry.kind == .file and source) sources.add(name);
    }
    return .{ .dirs = dirs.sorted(), .files = files.sorted(), .sources = sources.sorted() };
}

/// Returns the text of a file that the build's graph depends on, or null when it is missing.
fn contents(b: *Build, path: []const u8) ?[]const u8 {
    const read = std.Io.Dir.cwd().readFileAlloc(b.graph.io, path, b.allocator, .limited(1 << 20));
    const text = read catch |err| switch (err) {
        error.FileNotFound => return null,
        else => std.debug.panic("{s}: {t}", .{ path, err }),
    };
    b.dependOnFileContents(.{ .cwd_relative = path });
    return text;
}

/// Returns the non-empty lines of `dir/file`, or none when the file is missing.
fn lines(b: *Build, dir: []const u8, file: []const u8) []const []const u8 {
    const text = contents(b, b.pathJoin(&.{ dir, file })) orelse return &.{};
    var out: Strings = .{ .b = b };
    var it = std.mem.tokenizeAny(u8, text, "\r\n");
    while (it.next()) |line| out.add(line);
    return out.list.items;
}

fn isCxx(file: []const u8) bool {
    for ([_][]const u8{ ".cpp", ".cc", ".cxx" }) |extension_name| {
        if (std.mem.endsWith(u8, file, extension_name)) return true;
    }
    return false;
}

/// The flags every extension source takes: the CPython headers and Nanocode's defaults.
fn extensionFlags(b: *Build) []const []const u8 {
    return b.allocator.dupe([]const u8, &.{
        "-DNDEBUG",
        "-DCYTHON_LIMITED_API=1",
        "-fvisibility=hidden",
        "-I",
        fromRoot(b, "src/python/capi/include"),
        "-I",
        fromRoot(b, "src/python/capi/include/cpython"),
    }) catch @panic("OOM");
}

/// The flags of C code on the runtime's headers: freestanding, with the target's needs.
fn cFlags(b: *Build, target: Build.ResolvedTarget, extra: []const []const u8) []const []const u8 {
    var flags: Strings = .{ .b = b };
    flags.addAll(&.{ "-ffreestanding", "-nostdlibinc", "-fno-sanitize=all", "-w" });
    if (target.result.cpu.arch.isWasm()) {
        flags.addAll(&.{ "-fwasm-exceptions", "-mllvm", "-wasm-enable-sjlj", wasm_cpu });
    } else {
        flags.addAll(&platform_macros);
    }
    // Clang's own headers come before any libc headers the target adds.
    flags.addAll(&.{ "-I", fromRoot(b, rt ++ "/include"), "-I", zigLib(b, "include") });
    flags.addAll(extra);
    return flags.list.items;
}

/// The flags of C++ code on Zig's libc++ headers and the runtime's C headers.
fn cxxFlags(b: *Build, target: Build.ResolvedTarget, extra: []const []const u8) []const []const u8 {
    var flags: Strings = .{ .b = b };
    flags.addAll(&.{ "-ffreestanding", "-nostdlibinc", "-nostdinc++", "-fno-sanitize=all", "-w" });
    if (target.result.cpu.arch.isWasm()) {
        flags.addAll(&.{ "-fwasm-exceptions", wasm_cpu });
    } else {
        flags.addAll(&platform_macros);
    }
    flags.addAll(&.{
        "-include", fromRoot(b, rt ++ "/cxx/libcxx_config.h"),
        "-I",       fromRoot(b, rt ++ "/cxx"),
        "-I",       zigLib(b, "libcxx/include"),
        "-I",       zigLib(b, "libcxxabi/include"),
        "-I",       fromRoot(b, rt ++ "/include"),
        "-I",       zigLib(b, "include"),
    });
    flags.addAll(extra);
    return flags.list.items;
}

/// Returns a path of the repository as a string, for a compiler flag.
fn fromRoot(b: *Build, sub: []const u8) []const u8 {
    return b.pathJoin(&.{ b.user_input_options.get("root").?.scalar, sub });
}

/// Returns a path of the repository as a file that the build tracks.
fn at(b: *Build, sub: []const u8) LazyPath {
    return .{ .cwd_relative = fromRoot(b, sub) };
}

/// Returns a path in the lib directory of the Zig that runs the build, which holds the
/// musl, libc++ and clang header sources the runtime compiles.
fn zigLib(b: *Build, sub: []const u8) []const u8 {
    const exe_dir = std.fs.path.dirname(b.graph.zig_exe) orelse ".";
    return b.pathJoin(&.{ exe_dir, "lib", sub });
}

/// Returns the target C code compiles for. Wasm C and C++ throw with wasm exceptions, and
/// the backend fails on a cleanup pad unless the target enables them.
fn cTarget(b: *Build, target: Build.ResolvedTarget) Build.ResolvedTarget {
    if (!target.result.cpu.arch.isWasm()) return target;
    var query = target.query;
    query.cpu_features_add.addFeatureSet(std.Target.wasm.featureSet(&.{
        .exception_handling, .bulk_memory, .nontrapping_fptoint, .sign_ext, .mutable_globals,
    }));
    return b.resolveTargetQuery(query);
}

/// Compiles one source to its own object.
fn object(b: *Build, module: *Build.Module, source: LazyPath, flags: []const []const u8) LazyPath {
    const obj = b.addObject(.{ .name = "capi", .root_module = b.createModule(.{
        .target = cTarget(b, module.resolved_target.?),
        .optimize = module.optimize.?,
        .pic = true,
        .strip = module.optimize.? != .debug,
        .sanitize_c = .off,
    }) });
    obj.link_function_sections = true;
    obj.link_data_sections = true;
    obj.root_module.addCSourceFile(.{ .file = source, .flags = flags });
    return obj.getEmittedBin();
}

/// Compiles a wasm source once, and returns a source that includes it and appends the table
/// of its address-taken functions as `zembed_rt_arity_<index>`.
fn arityWrapper(
    b: *Build,
    module: *Build.Module,
    source: LazyPath,
    name: []const u8,
    flags: []const []const u8,
    index: u32,
) LazyPath {
    const run = b.addRunArtifact(tool(b, "arity"));
    run.addFileArg(object(b, module, source, flags));
    run.addFileArg(source);
    run.addArg(b.fmt("{d}", .{index}));
    return run.addOutputFileArg(b.fmt("arity_{d}_{s}", .{ index, name }));
}

/// The program `name`.zig beside this file.
fn tool(b: *Build, name: []const u8) *Build.Step.Compile {
    return b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
        .root_source_file = b.path(b.fmt("{s}.zig", .{name})),
        .target = b.graph.host,
        .optimize = .Debug,
    }) });
}

/// Writes the registry: each named unit's PyInit function, and on wasm the arity tables.
fn registrySource(b: *Build, units: []const Unit, tables: ?u32) LazyPath {
    var text: std.Io.Writer.Allocating = .init(b.allocator);
    registryText(b, &text.writer, units, tables) catch @panic("OOM");
    return b.addWriteFiles().add("zembed_rt_registry.c", text.written());
}

fn registryText(b: *Build, w: *std.Io.Writer, units: []const Unit, tables: ?u32) !void {
    try w.writeAll("#include \"zembed_rt.h\"\n");
    for (units) |unit| if (unit.name) |name| {
        try w.print("struct _object *{s}(void);\n", .{initName(b, name)});
    };
    try w.writeAll("const struct zembed_rt_extension zembed_rt_extensions[] = {\n");
    for (units) |unit| if (unit.name) |name| {
        try w.print("    {{\"{s}\", {s}}},\n", .{ name, initName(b, name) });
    };
    try w.writeAll("    {0, 0},\n};\n");
    const count = tables orelse return;
    for (0..count) |i| try w.print("extern const unsigned zembed_rt_arity_{d}[];\n", .{i});
    try w.writeAll("const unsigned *const zembed_rt_arity_tables[] = {\n");
    for (0..count) |i| try w.print("    zembed_rt_arity_{d},\n", .{i});
    try w.writeAll("    0,\n};\n");
}

fn initName(b: *Build, name: []const u8) []const u8 {
    const symbol = std.mem.replaceOwned(u8, b.allocator, name, ".", "_") catch @panic("OOM");
    return b.fmt("PyInit_{s}", .{symbol});
}

/// Copies the musl sources from Zig's tree and the runtime's own C sources into one tree,
/// with the runtime's replacements for musl's internal headers in every directory. A quoted
/// include searches the including file's directory first, so musl's sources and headers find
/// the replacements before musl's own.
fn muslTree(b: *Build) LazyPath {
    const tree = b.addWriteFiles();
    const musl = LazyPath{ .cwd_relative = zigLib(b, "libc/musl/src") };
    const headers = list(b, fromRoot(b, rt ++ "/internal"));
    for (musl_dirs ++ [_][]const u8{"internal"}) |dir| {
        if (!std.mem.eql(u8, dir, "internal")) {
            _ = tree.addCopyDirectory(musl.path(b, dir), dir, .{});
        }
        for (musl_internal) |file| {
            const from = musl.path(b, b.fmt("internal/{s}", .{file}));
            _ = tree.addCopyFile(from, b.fmt("{s}/{s}", .{ dir, file }));
        }
        for (headers.files) |file| {
            const from = at(b, b.fmt("{s}/internal/{s}", .{ rt, file }));
            _ = tree.addCopyFile(from, b.fmt("{s}/{s}", .{ dir, file }));
        }
    }
    for (rt_sources) |file| {
        const from = at(b, b.fmt("{s}/{s}", .{ rt, file }));
        _ = tree.addCopyFile(from, b.fmt("internal/{s}", .{file}));
    }
    return tree.getDirectory();
}

/// The flags of musl's sources and the runtime's C sources.
fn internalFlags(b: *Build, target: Build.ResolvedTarget) []const []const u8 {
    return cFlags(b, target, &.{
        "-include", fromRoot(b, rt ++ "/internal/prelude.h"),
        "-I",       fromRoot(b, rt),
        "-I",       fromRoot(b, rt ++ "/internal"),
    });
}

/// Returns the paths in the source list `file`, dropping those that name wasm on native targets.
fn split(b: *Build, list_path: []const u8, wasm: bool) []const []const u8 {
    var out: Strings = .{ .b = b };
    const text = contents(b, fromRoot(b, list_path)) orelse std.debug.panic("{s} is missing", .{list_path});
    var it = std.mem.tokenizeAny(u8, text, " \r\n");
    while (it.next()) |file| {
        if (!wasm and std.mem.indexOf(u8, file, "wasm") != null) continue;
        out.add(if (std.mem.startsWith(u8, file, "src/")) file[4..] else file);
    }
    return out.list.items;
}

/// Returns the paths of the musl and runtime sources in the tree `muslTree` writes.
fn treeSources(b: *Build) []const []const u8 {
    var out: Strings = .{ .b = b };
    out.addAll(split(b, musl_sources, true));
    for (rt_sources) |file| out.add(b.fmt("internal/{s}", .{file}));
    return out.list.items;
}

/// The flags of a source from `lib_sources`: libc++ and libc++abi, or C for unwinding.
fn libFlags(b: *Build, target: Build.ResolvedTarget, file: []const u8) []const []const u8 {
    if (!isCxx(file)) {
        const include = zigLib(b, "libunwind/include");
        return cFlags(b, target, &.{ "-D_LIBUNWIND_HIDE_SYMBOLS", "-I", include });
    }
    return cxxFlags(b, target, &.{
        "-std=c++23",
        "-D_LIBCPP_BUILDING_LIBRARY",
        "-DLIBCXX_BUILDING_LIBCXXABI",
        "-D_LIBCXXABI_BUILDING_LIBRARY",
        "-D_LIBCXXABI_HAS_NO_THREADS",
        "-I",
        zigLib(b, "libcxx/src"),
    });
}

/// Returns the runtime as one static library for a wasm module, whose link takes only the
/// members the extensions reach.
fn runtimeLibrary(b: *Build, module: *Build.Module) *Build.Step.Compile {
    const target = module.resolved_target.?;
    const lib = b.addLibrary(.{ .name = "zembedrt", .root_module = b.createModule(.{
        .target = cTarget(b, target),
        .optimize = module.optimize.?,
        .strip = module.optimize.? != .debug,
        .sanitize_c = .off,
    }) });
    lib.link_function_sections = true;
    lib.link_data_sections = true;
    lib.root_module.addCSourceFiles(.{
        .root = muslTree(b),
        .files = treeSources(b),
        .flags = internalFlags(b, target),
    });
    const zig_lib = LazyPath{ .cwd_relative = zigLib(b, "") };
    for (split(b, lib_sources, true)) |file| {
        lib.root_module.addCSourceFile(.{
            .file = zig_lib.path(b, file),
            .flags = libFlags(b, target, file),
        });
    }
    const math = mathObject(b, target, .{ .optimize = module.optimize.?, .native = false });
    lib.root_module.addObject(math);
    return lib;
}

/// Compiles the runtime to one object per source for a native core.
fn runtimeObjects(
    b: *Build,
    module: *Build.Module,
    target: Build.ResolvedTarget,
    objects: *std.ArrayList(LazyPath),
) void {
    const tree = muslTree(b);
    const flags = internalFlags(b, target);
    const lib = LazyPath{ .cwd_relative = zigLib(b, "") };
    const gpa = b.allocator;
    for (treeSources(b)) |file| {
        const obj = object(b, module, tree.path(b, file), flags);
        objects.append(gpa, obj) catch @panic("OOM");
    }
    for (split(b, lib_sources, false)) |file| {
        const obj = object(b, module, lib.path(b, file), libFlags(b, target, file));
        objects.append(gpa, obj) catch @panic("OOM");
    }
    const math = mathObject(b, target, .{ .optimize = module.optimize.?, .native = true });
    objects.append(gpa, math.getEmittedBin()) catch @panic("OOM");
}

/// How `mathObject` builds the math functions.
const MathOptions = struct {
    /// The optimize mode of the core.
    optimize: std.lang.Optimize,
    /// Whether the object bundles compiler-rt for the prefix pass.
    native: bool,
};

/// The math functions in Zig. A native core bundles compiler-rt into the object, so the
/// prefix pass makes the runtime's builtins private as well.
fn mathObject(
    b: *Build,
    target: Build.ResolvedTarget,
    options: MathOptions,
) *Build.Step.Compile {
    const optimize = options.optimize;
    const obj = b.addObject(.{ .name = "capi_math", .root_module = b.createModule(.{
        .root_source_file = at(b, rt ++ "/math.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
        .strip = optimize != .debug,
    }) });
    obj.bundle_compiler_rt = options.native;
    return obj;
}

/// Runs the runtime's test program natively and on wasm, each checked against the same program built
/// on the host's libc and libc++.
fn tests(b: *Build) void {
    const step = b.step("test", "Run the C runtime's program natively and on wasm against the host's libc");
    const dir = at(b, "tests/python/capi/rt");
    const unit = Unit{ .root = dir, .files = &.{ "test.c", "test.cpp" }, .flags = &.{"-DCAPI_RT"} };
    const reference_module = b.createModule(.{
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .link_libc = true,
        .link_libcpp = true,
    });
    const reference = b.addExecutable(.{
        .name = "capi-rt-reference",
        .root_module = reference_module,
    });
    reference.root_module.addCSourceFiles(.{
        .root = dir,
        .files = &.{ "test.c", "test.cpp", "reference.c" },
    });
    const oracle = b.addRunArtifact(reference);
    oracle.setCwd(b.tmpPath());
    const expected = oracle.captureStdOut(.{});

    // The native host links its own libc and libc++ and runs the program's C++ half on them,
    // beside the runtime's, which must not meet them.
    const native = b.addExecutable(.{ .name = "capi-rt-native", .root_module = b.createModule(.{
        .root_source_file = dir.path(b, "native.zig"),
        .target = b.graph.host,
        .optimize = .ReleaseSafe,
        .link_libc = true,
        .link_libcpp = true,
    }) });
    native.root_module.addCSourceFiles(.{ .root = dir, .files = &.{"test.cpp"} });
    linkUnits(b, native.root_module, &.{unit});
    const native_run = b.addRunArtifact(native);
    native_run.addFileArg(expected);
    native_run.expectExitCode(0);
    step.dependOn(&native_run.step);

    const wasm = b.addExecutable(.{ .name = "capi-rt-wasm", .root_module = b.createModule(.{
        .root_source_file = dir.path(b, "host.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .wasm32,
            .os_tag = .freestanding,
            .cpu_features_add = std.Target.wasm.featureSet(&.{
                .exception_handling,
                .bulk_memory,
                .nontrapping_fptoint,
                .sign_ext,
                .mutable_globals,
            }),
        }),
        .optimize = .ReleaseSmall,
    }) });
    wasm.entry = .disabled;
    wasm.rdynamic = true;
    linkUnits(b, wasm.root_module, &.{unit});
    const wasm_run = b.addSystemCommand(&.{ "node", "--no-warnings" });
    wasm_run.addFileArg(dir.path(b, "run.mjs"));
    wasm_run.addArtifactArg(wasm);
    wasm_run.addFileArg(expected);
    wasm_run.expectExitCode(0);
    step.dependOn(&wasm_run.step);
}
