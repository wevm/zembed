//! Mechanical rules that review should not have to catch. Run from the repository root.
//!
//! 1. Engine layering: a file directly under `src` imports only `std`, `builtin`, `root` (the
//!    `zembed_modules` flag), and other files directly under `src`. The engine never reaches the
//!    cell or a host.
//! 2. Engine purity: no file directly under `src` uses `std.Io`, a clock, entropy, a process,
//!    or the page allocator. The host supplies every buffer and every effect (AGENTS.md, Layers).
//!    `snapshot_fuzz.zig` is a fuzz root and may use the testing allocator.
//! 3. `src/cell/cellrun.zig` is a pure core: it imports only `std` and follows rule 2. The Intl
//!    formatter under `src/intl` imports only `std` and its own files, and follows rule 2.
//! 4. Removed and deprecated APIs from Zig 0.15 to 0.17 (AGENTS.md, Zig rules, Version).
//! 5. No `anyerror` outside a vtable, which is marked `// tidy: vtable` on the same line.
//! 6. No semicolons or em dashes in Markdown prose outside code (AGENTS.md, Prose).
//! 7. Every `zig` block of `README.md` is lines copied whole from a program in `examples`,
//!    which `zig build examples` runs, so each example in the README runs as shown.
//! 8. Each numbered spec follows the section order in `specs/template.md`.
//! 9. Each TypeScript example in the README creates its own machine.
//! 10. The README holds only Overview, Quick Prompt, Usage (one example per SDK), Installation
//!     and Tools (one example per tool). Guides go in the manual under `site`.
//! 11. Each Intl table file under `src/intl/data` holds the SHA-256 of its body in its header,
//!     and a locale file names its own tag there. `sdk.locales.builtin` binds snapshots by that
//!     sum without hashing the body at creation.
//! 12. Each mutation in a `mutations.json` table finds its text exactly once in its file, so a
//!     change that moves the text updates the table with it. `tools/mutate.zig` plants them, and
//!     only the Nightly run plants every one.
//!
//! zempo's `src/tidy.zig` does the same job.
const std = @import("std");

const banned = [_][]const u8{
    "std.Io",                  "std.time",               "std.crypto.random", "std.process", "std.posix", "std.os",
    "std.heap.page_allocator", "std.heap.smp_allocator", "std.Thread",        "std.fs.",
};

const deprecated = [_]struct { []const u8, []const u8 }{
    .{ "@intFromEnum(", "use @backingInt (0.17)" },
    .{ "@enumFromInt(", "use @fromBackingInt (0.17)" },
    .{ "std.fmt.allocPrint(", "use gpa.print (0.17)" },
    .{ "std.heap.DebugAllocator", "use std.heap.SafeAllocator (0.17)" },
    .{ "usingnamespace", "removed in 0.15" },
    .{ "std.io.getStdOut", "removed; use std.Io.File.stdout()" },
    .{ "BoundedArray", "removed in 0.15; take a caller buffer" },
    .{ "std.time.Timer", "replaced by std.Io.Timestamp (0.16)" },
    .{ "errdefer |", "removed in 0.17" },
    .{ "std.meta.fields(", "use @typeInfo(T).@\"struct\".field_names (0.17)" },
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var problems: usize = 0;
    var files: usize = 0;
    for ([_][]const u8{ "src", "tools", "tests", "bench", "examples", "build.zig" }) |root| {
        var walker_paths: std.ArrayList([]const u8) = .empty;
        try collect(arena, io, root, &walker_paths);
        for (walker_paths.items) |path| {
            files += 1;
            const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20));
            if (std.mem.endsWith(u8, path, ".zig")) problems += checkZig(path, text);
            if (std.mem.endsWith(u8, path, ".zint")) problems += checkZint(path, text);
        }
    }
    for ([_][]const u8{ "specs", "tests" }) |root| {
        var tables: std.ArrayList([]const u8) = .empty;
        try collect(arena, io, root, &tables);
        for (tables.items) |path| {
            if (!std.mem.endsWith(u8, path, "mutations.json")) continue;
            files += 1;
            problems += try checkMutations(arena, io, path);
        }
    }
    var docs: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "AGENTS.md", "README.md", "CHANGELOG.md", "bench/README.md", "specs" }) |root| try collect(
        arena,
        io,
        root,
        &docs,
    );
    const template = try std.Io.Dir.cwd().readFileAlloc(io, "specs/template.md", arena, .limited(16 << 20));
    for (docs.items) |path| {
        if (!std.mem.endsWith(u8, path, ".md")) continue;
        files += 1;
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20));
        const chapter = std.mem.startsWith(u8, path, "specs/") and
            std.mem.endsWith(u8, path, "/README.md") and
            std.ascii.isDigit(std.fs.path.basename(std.fs.path.dirname(path).?)[0]);
        problems += checkProse(path, text, if (chapter) template else null);
    }
    var programs: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{"examples"}) |root| try collect(
        arena,
        io,
        root,
        &programs,
    );
    var sources: std.ArrayList(Source) = .empty;
    for (programs.items) |path| {
        // Only the top-level programs run in the example suites.
        const name = std.fs.path.basename(path);
        if (!std.mem.eql(u8, std.fs.path.dirname(path).?, "examples")) continue;
        if (!std.mem.endsWith(u8, name, ".zig")) continue;
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20));
        try sources.append(
            arena,
            .{ .path = path, .text = try std.mem.concat(arena, u8, &.{ "\n", text }) },
        );
    }
    const readme = try std.Io.Dir.cwd().readFileAlloc(io, "README.md", arena, .limited(16 << 20));
    problems += try checkReadme(arena, readme, sources.items);
    problems += checkReadmeShape(readme);
    std.debug.print("tidy: {d} files, {d} problems\n", .{ files, problems });
    if (problems != 0) std.process.exit(1);
}

/// Checks an Intl table file's header against its body and its name (rule 11). The layout
/// is in `src/intl/gen/zint.mjs`: the tag at 24, 16 bytes zero padded, and the sum at 40.
fn checkZint(path: []const u8, bytes: []const u8) usize {
    if (bytes.len < 96 or !std.mem.eql(u8, bytes[0..4], "ZINT")) return report(path, 1, "an Intl table file starts with a ZINT header", "a short or foreign file");
    var sum: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[96..], &sum, .{});
    if (!std.mem.eql(u8, &sum, bytes[40..72])) return report(path, 1, "an Intl table file holds its body's SHA-256", "another sum");
    const locale = std.mem.readInt(u16, bytes[6..8], .little) == 1;
    const raw = bytes[24..40];
    const tag = raw[0 .. std.mem.indexOfScalar(u8, raw, 0) orelse raw.len];
    const name = std.fs.path.stem(path);
    if (locale and !std.mem.eql(u8, tag, name)) return report(path, 1, "a locale file names its own tag", tag);
    std.debug.assert(bytes.len >= 96);
    std.debug.assert(sum.len == 32);
    return 0;
}

/// The fields of a mutation table that name a text to patch. `tools/mutate.zig` reads the rest.
const Mutations = struct {
    file: []const u8,
    code: []const struct { id: []const u8, file: []const u8 = "", find: []const u8 },
};

/// Checks that each mutation of a table finds its text exactly once (rule 12).
fn checkMutations(arena: std.mem.Allocator, io: std.Io, path: []const u8) !usize {
    const cwd = std.Io.Dir.cwd();
    const text = try cwd.readFileAlloc(io, path, arena, .limited(16 << 20));
    const table = try std.json.parseFromSliceLeaky(Mutations, arena, text, .{
        .ignore_unknown_fields = true,
    });
    const source = try cwd.readFileAlloc(io, table.file, arena, .limited(16 << 20));
    var problems: usize = 0;
    for (table.code) |m| {
        std.debug.assert(m.find.len > 0);
        const target = if (m.file.len > 0)
            try cwd.readFileAlloc(io, m.file, arena, .limited(16 << 20))
        else
            source;
        const count = std.mem.count(u8, target, m.find);
        if (count == 1) continue;
        const found = try arena.print("{d} times for {s}", .{ count, m.id });
        problems += report(path, 1, "a mutation finds its text exactly once in its file", found);
    }
    std.debug.assert(problems <= table.code.len);
    return problems;
}

fn collect(
    arena: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    const cwd = std.Io.Dir.cwd();
    var dir = cwd.openDir(io, root, .{ .iterate = true }) catch |err| switch (err) {
        error.NotDir => return out.append(arena, try arena.dupe(u8, root)),
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.indexOf(u8, entry.path, "fixtures") != null) continue;
        try out.append(arena, try std.fs.path.join(arena, &.{ root, entry.path }));
    }
}

fn checkZig(path: []const u8, text: []const u8) usize {
    var problems: usize = 0;
    const in_engine = std.mem.startsWith(u8, path, "src/") and
        std.mem.indexOfScalarPos(u8, path, 4, '/') == null and
        !std.mem.eql(u8, path, "src/snapshot_fuzz.zig");
    const in_core = std.mem.eql(u8, path, "src/cell/cellrun.zig");
    const in_intl = std.mem.startsWith(u8, path, "src/intl/");
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        const code = stripComment(line);
        if (in_engine or in_core or in_intl) {
            if (importOf(code)) |target| {
                const own = std.mem.endsWith(u8, target, ".zig") and std.mem.indexOfScalar(u8, target, '/') == null;
                const ok = std.mem.eql(u8, target, "std") or (in_intl and own) or
                    (in_engine and (std.mem.eql(u8, target, "builtin") or std.mem.eql(u8, target, "root") or
                        (std.mem.endsWith(u8, target, ".zig") and std.mem.indexOfScalar(u8, target, '/') == null) or
                        std.mem.endsWith(u8, target, ".js") or std.mem.endsWith(u8, target, ".bin") or
                        std.mem.endsWith(u8, target, ".txt")));
                if (!ok) problems += report(path, number, "the engine and src/intl import only std and their own files, and cellrun only std", target);
            }
            for (banned) |name| {
                var at: usize = 0;
                while (std.mem.indexOfPos(u8, code, at, name)) |i| : (at = i + name.len) {
                    // An in-memory `std.Io.Writer` or `Reader` over a caller's buffer is no I/O.
                    if (std.mem.startsWith(u8, code[i..], "std.Io.Writer")) continue;
                    if (std.mem.startsWith(u8, code[i..], "std.Io.Reader")) continue;
                    problems += report(path, number, "the engine is pure: no I/O, clock, entropy, process, or page allocator", name);
                    break;
                }
            }
        }
        for (deprecated) |entry| {
            if (std.mem.indexOf(u8, code, entry[0]) != null and !std.mem.endsWith(u8, path, "tools/tidy.zig"))
                problems += report(path, number, entry[1], entry[0]);
        }
        if (std.mem.indexOf(u8, code, "anyerror") != null and
            std.mem.indexOf(u8, line, "tidy: vtable") == null and
            !std.mem.endsWith(u8, path, "tools/tidy.zig"))
            problems += report(path, number, "named error sets at boundaries; mark a vtable with `// tidy: vtable`", "anyerror");
    }
    return problems;
}

fn nextSection(lines: *std.mem.SplitIterator(u8, .scalar)) ?[]const u8 {
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "## ")) return line;
    }
    return null;
}

fn checkProse(path: []const u8, text: []const u8, template: ?[]const u8) usize {
    var problems: usize = 0;
    var sections = std.mem.splitScalar(u8, template orelse "", '\n');
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: usize = 0;
    var fenced = false;
    while (lines.next()) |line| {
        number += 1;
        if (std.mem.startsWith(u8, std.mem.trimStart(u8, line, " "), "```")) {
            fenced = !fenced;
            continue;
        }
        if (fenced) continue;
        if (template != null and std.mem.startsWith(u8, line, "## ")) {
            const expected = nextSection(&sections) orelse "end of specs/template.md";
            if (!std.mem.eql(u8, expected, line)) return problems + report(path, number, expected, line);
        }
        const prose = withoutCode(line);
        if (std.mem.indexOf(u8, prose, "\u{2014}") != null) problems += report(
            path,
            number,
            "no em dashes in prose",
            "\u{2014}",
        );
        if (std.mem.indexOfScalar(u8, prose, ';') != null) problems += report(
            path,
            number,
            "no semicolons in prose",
            ";",
        );
    }
    if (nextSection(&sections)) |missing| problems += report(path, number, missing, "end of spec");
    return problems;
}

const readme_sections = [_][]const u8{
    "Overview", "Quick Prompt", "Usage", "Installation", "Tools",
};
const usage_sections = [_][]const u8{ "TypeScript", "Zig", "Rust", "Swift" };

/// The README holds only these sections, the usage example per SDK and one example per tool.
/// Guides, recovery, manual cells and other features belong in the manual under `site`.
fn checkReadmeShape(readme: []const u8) usize {
    var problems: usize = 0;
    var lines = std.mem.splitScalar(u8, readme, '\n');
    var number: usize = 0;
    var section: []const u8 = "";
    var examples: usize = 0;
    var fenced = false;
    while (lines.next()) |line| {
        number += 1;
        if (std.mem.startsWith(u8, line, "```")) {
            if (!fenced and std.mem.eql(u8, section, "Tools") and line.len > 3) examples += 1;
            fenced = !fenced;
            if (fenced and examples == 2) problems += report(
                "README.md",
                number,
                "a tool shows one example; move the rest to its guide in site",
                line,
            );
            continue;
        }
        if (fenced) continue;
        if (std.mem.startsWith(u8, line, "## ")) {
            section = line[3..];
            if (!listed(&readme_sections, section)) problems += report(
                "README.md",
                number,
                "the README holds Overview, Quick Prompt, Usage, Installation and Tools",
                line,
            );
        } else if (std.mem.startsWith(u8, line, "### ")) {
            examples = 0;
            if (std.mem.eql(u8, section, "Usage") and !listed(&usage_sections, line[4..]))
                problems += report(
                    "README.md",
                    number,
                    "Usage shows one example per SDK; put guides in site",
                    line,
                );
        }
    }
    return problems;
}

fn listed(names: []const []const u8, name: []const u8) bool {
    for (names) |entry| if (std.mem.eql(u8, entry, name)) return true;
    return false;
}

const Source = struct { path: []const u8, text: []const u8 };

/// Check each example independently. Setup from an earlier fence does not carry over.
fn checkReadme(arena: std.mem.Allocator, readme: []const u8, sources: []const Source) !usize {
    var problems: usize = 0;
    var lines = std.mem.splitScalar(u8, readme, '\n');
    var number: usize = 0;
    var block: ?struct { lang: []const u8, start: usize, from: usize } = null;
    var offset: usize = 0;
    while (lines.next()) |line| {
        number += 1;
        const at = offset;
        offset += line.len + 1;
        if (!std.mem.startsWith(u8, line, "```")) continue;
        if (block) |b| {
            block = null;
            const body = readme[b.from..at];
            if (std.mem.eql(u8, b.lang, "ts")) {
                if (std.mem.indexOf(u8, body, "Runtime.create(") == null)
                    problems += report("README.md", b.start, "include Runtime.create here", b.lang);
                continue;
            }
            const needle = try std.mem.concat(arena, u8, &.{ "\n", body });
            const ext = ".zig";
            const found = for (sources) |source| {
                if (std.mem.endsWith(
                    u8,
                    source.path,
                    ext,
                ) and std.mem.indexOf(u8, source.text, needle) != null) break true;
            } else false;
            if (!found) problems += report(
                "README.md",
                b.start,
                "a README example is lines of a program in examples",
                b.lang,
            );
            continue;
        }
        const lang = std.mem.trim(u8, line[3..], " ");
        block = if (std.mem.eql(u8, lang, "zig") or std.mem.eql(u8, lang, "ts")) .{
            .lang = lang,
            .start = number,
            .from = offset,
        } else null;
        // Other blocks are skipped to their closing fence.
        if (block == null and lang.len > 0) while (lines.next()) |inner| {
            number += 1;
            offset += inner.len + 1;
            if (std.mem.startsWith(u8, inner, "```")) break;
        };
    }
    return problems;
}

/// The line with inline code spans removed, so `a; b` inside backticks is not prose.
fn withoutCode(line: []const u8) []const u8 {
    const S = struct {
        var buffer: [4096]u8 = undefined;
    };
    var len: usize = 0;
    var in_code = false;
    for (line) |c| {
        if (c == '`') {
            in_code = !in_code;
            continue;
        }
        if (!in_code and len < S.buffer.len) {
            S.buffer[len] = c;
            len += 1;
        }
    }
    return S.buffer[0..len];
}

fn stripComment(line: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, line, "//") orelse return line;
    // A `//` inside a string literal is not a comment.
    if (std.mem.count(u8, line[0..at], "\"") % 2 == 1) return line;
    return line[0..at];
}

fn importOf(code: []const u8) ?[]const u8 {
    const key = "@import(\"";
    const start = (std.mem.indexOf(u8, code, key) orelse return null) + key.len;
    const end = std.mem.indexOfScalarPos(u8, code, start, '"') orelse return null;
    return code[start..end];
}

fn report(path: []const u8, line: usize, rule: []const u8, found: []const u8) usize {
    std.debug.print("{s}:{d}: {s} (found {s})\n", .{ path, line, rule, found });
    return 1;
}
