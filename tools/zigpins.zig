//! Pins a release's C libraries in a `build.zig.zon`, one lazy dependency for each archive, so a
//! Zig build fetches the one library it links and checks it by Zig's content hash:
//!
//!     zig run tools/zigpins.zig -- ZIG build.zig.zon TAG DIR [URL]
//!
//! URL is the folder of the published archives, by default the release's.
//! DIR holds one `zembedcore-TAG-TARGET-IMAGE.tar.gz` for each target and image, which holds the
//! library under the name that `bindings/zig/build.zig` links, `libzembedcore.a` or
//! `zembedcore.lib`. The file is at the top of the archive: Zig 0.17.1's `zig fetch` caches an
//! archive with a root directory under a hash that a later build refuses.
const std = @import("std");
const assert = std.debug.assert;

const releases = "https://github.com/wevm/zembed/releases/download";

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 5 and args.len != 6) {
        std.debug.print("usage: zigpins ZIG ZON TAG DIR [URL]\n", .{});
        std.process.exit(2);
    }
    const zig, const zon, const tag, const dir = args[1..5].*;
    const url = if (args.len == 6) args[5] else try arena.print("{s}/{s}", .{ releases, tag });
    const prefix = try arena.print("zembedcore-{s}-", .{tag});
    const suffix = ".tar.gz";

    var names: std.ArrayList([]const u8) = .empty;
    var archives = try std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true });
    defer archives.close(io);
    var it = archives.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, prefix) or !std.mem.endsWith(u8, entry.name, suffix)) continue;
        try names.append(arena, try arena.dupe(u8, entry.name));
    }
    if (names.items.len == 0) return error.NoArchives;
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);

    // Zig compresses each library again, for about 7 s, so the fetches run side by side.
    const fetches = try arena.alloc(std.Io.Future(anyerror![]const u8), names.items.len);
    for (fetches, names.items) |*fetch, name| fetch.* = io.async(hashOf, .{ arena, io, zig, dir, name });

    var pins: std.Io.Writer.Allocating = .init(arena);
    try pins.writer.writeAll(".dependencies = .{\n");
    for (fetches, names.items) |*fetch, name| {
        const hash = try fetch.await(io);
        assert(hash.len != 0);
        // The dependency's name holds no version, so `build.zig` finds it in every release.
        try pins.writer.print(
            \\        .@"zembedcore-{s}" = .{{
            \\            .url = "{s}/{s}",
            \\            .hash = "{s}",
            \\            .lazy = true,
            \\        }},
            \\
        , .{ name[prefix.len .. name.len - suffix.len], url, name, hash });
    }
    try pins.writer.writeAll("    },\n");

    const text = try std.Io.Dir.cwd().readFileAlloc(io, zon, arena, .limited(1 << 20));
    const start = std.mem.indexOf(u8, text, ".dependencies = .{") orelse return error.NoDependencies;
    // The list ends on its own line, or on this one while it is empty.
    const rest = text[start..];
    const end = if (std.mem.startsWith(u8, rest, ".dependencies = .{},\n"))
        ".dependencies = .{},\n".len
    else
        (std.mem.indexOf(u8, rest, "\n    },\n") orelse return error.NoDependencies) + "\n    },\n".len;
    try std.Io.Dir.cwd().writeFile(io, .{
        .sub_path = zon,
        .data = try std.mem.concat(arena, u8, &.{ text[0..start], pins.written(), rest[end..] }),
    });
}

/// Returns the hash that a consumer's build checks, which `zig fetch` computes.
fn hashOf(arena: std.mem.Allocator, io: std.Io, zig: []const u8, dir: []const u8, name: []const u8) anyerror![]const u8 {
    const run = try std.process.run(arena, io, .{ .argv = &.{ zig, "fetch", try std.fs.path.join(arena, &.{ dir, name }) } });
    if (run.term != .exited or run.term.exited != 0) {
        std.debug.print("{s}: {s}\n", .{ name, run.stderr });
        return error.FetchFailed;
    }
    return std.mem.trim(u8, run.stdout, " \n");
}
