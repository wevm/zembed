//! Push a GitHub mount's edits to a git checkout, run a native command there, and merge back.
const std = @import("std");
const sdk = @import("sdk");
const hand = @import("hand/checkout.zig");
const expect = std.testing.expect;
const equal = std.testing.expectEqualStrings;

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var nonce: [8]u8 = undefined;
    io.random(&nonce);
    const scratch = try arena.print("/tmp/zembed-checkout-{x}", .{&nonce});
    defer std.Io.Dir.cwd().deleteTree(io, scratch) catch {};
    const origin = try std.fs.path.join(arena, &.{ scratch, "origin" });
    const root = try std.fs.path.join(arena, &.{ scratch, "hand" });
    const commit = try seed(init, origin);
    try run(init, scratch, &.{ "git", "clone", "-q", "--no-checkout", origin, root });
    try run(init, root, &.{ "git", "checkout", "-q", "--detach", &commit });

    // The Brain mounts the repository through GitHub's API. This fetcher answers from origin.
    var github: Origin = .{ .init = init, .path = origin };
    var repo = try sdk.github.GitHub.init(init.gpa, .{
        .owner = "wevm",
        .repo = "prices",
        .ref = "main",
    }, .{ .context = &github, .get = Origin.get });
    defer repo.deinit();
    var brain = try sdk.Runtime.createLite(init.gpa, io, .{
        .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = repo.backend() }} })},
        .cwd = "/repo",
    });
    defer brain.deinit();
    _ = try brain.fs.writeFile(.{ .path = "prices.csv", .data = "apple,3\npear,2\nplum,5\n" });
    try brain.fs.rename(.{ .path = "docs", .dest = "manual" });
    try brain.fs.mkdir(.{ .path = "tools" });
    _ = try brain.fs.writeFile(.{ .path = "tools/total.awk", .data = total_awk });
    // Git lists neither an empty directory nor its mode, so the adapter reads both from disk.
    try brain.fs.mkdir(.{ .path = "cache" });
    try brain.fs.chmod(.{ .path = "cache", .mode = 0o700 });
    // A guest's `git add` on a mount with history leaves its index and objects below `.git`.
    try brain.fs.mkdir(.{ .path = ".git/objects/ab", .recursive = true });
    _ = try brain.fs.writeFile(.{ .path = ".git/index", .data = "guest index" });
    _ = try brain.fs.writeFile(.{ .path = ".git/objects/ab/cdef", .data = "guest object" });
    const outgoing = try brain.fs.changes(arena, "/repo");
    try equal(&commit, outgoing.version.?);

    // The Hand takes the edits and gives back the same record before it runs anything.
    var checkout = try hand.Checkout.open(init.gpa, io, .{
        .root = root,
        .environ = init.environ_map,
    });
    defer checkout.deinit();
    try checkout.push(outgoing);
    try equal("apple,3\npear,2\nplum,5\n", try readDisk(init, root, "prices.csv"));
    try equal("Read the FAQ.\n", try readDisk(init, root, "manual/guide.md"));
    try expect(!try exists(init, root, "docs"));
    try expect(!std.mem.eql(u8, "guest index", try readDisk(init, root, ".git/index")));
    try expect(!try exists(init, root, ".git/objects/ab/cdef"));
    const unchanged = try checkout.pull(arena, .{ .base = outgoing });
    const same = try brain.fs.apply(arena, "/repo", .{ .changes = unchanged, .base = outgoing });
    try expect(same.status == .committed);
    try expect(same.paths.len == 0);

    // The Brain edits again while the Hand runs a script of the commit on the pushed files.
    _ = try brain.fs.writeFile(.{ .path = "README.md", .data = "# Prices v2\n" });
    try run(init, root, &.{ "sh", "check.sh" });
    const incoming = try checkout.pull(arena, .{ .base = outgoing });
    const applied = try brain.fs.apply(arena, "/repo", .{ .changes = incoming, .base = outgoing });
    try expect(applied.status == .committed);
    const changed = [_][]const u8{
        "/latest", "/manual/guide.md", "/notes", "/out", "/out/status", "/report.txt",
    };
    try expect(applied.paths.len == changed.len);
    for (changed, applied.paths) |want, got| try equal(want, got);
    var buf: [64]u8 = undefined;
    try equal("# Prices v2\n", try brain.fs.readFile(.{ .path = "README.md", .buffer = &buf }));
    try equal("total 10\n", try brain.fs.readFile(.{ .path = "report.txt", .buffer = &buf }));
    try equal("ok\n", try brain.fs.readFile(.{ .path = "out/status", .buffer = &buf }));
    try equal("total 10\n", try brain.fs.readFile(.{ .path = "latest", .buffer = &buf }));
    const guide = try brain.fs.readFile(.{ .path = "manual/guide.md", .buffer = &buf });
    try equal("Read the FAQ.\nRun check.sh for the total.\n", guide);
    const draft = brain.fs.readFile(.{ .path = "notes/draft.md", .buffer = &buf });
    try std.testing.expectError(error.NotFound, draft);
    // The guest's own commit state stays in the runtime.
    try equal("guest index", try brain.fs.readFile(.{ .path = ".git/index", .buffer = &buf }));
    try checkConflict(init, &brain, &checkout, outgoing);
    try checkRefusals(init, &checkout, scratch);
    try std.Io.File.stdout().writeStreamingAll(io, "pushed, ran check.sh, merged 6 paths\n");
}

// Both sides change one file: the merge refuses the Hand's whole record and writes nothing.
fn checkConflict(
    init: std.process.Init,
    brain: *sdk.Runtime,
    checkout: *hand.Checkout,
    outgoing: hand.Changes,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try brain.fs.writeFile(.{ .path = "prices.csv", .data = "apple,3\npear,2\nplum,6\n" });
    try run(init, checkout.root, &.{ "sh", "-c", "echo fig,4 >> prices.csv && echo x > extra" });
    const incoming = try checkout.pull(arena, .{ .base = outgoing });
    const clash = try brain.fs.apply(arena, "/repo", .{ .changes = incoming, .base = outgoing });
    try expect(clash.status == .conflict);
    try expect(clash.paths.len == 1);
    try equal("/prices.csv", clash.paths[0]);
    var buf: [64]u8 = undefined;
    const prices = try brain.fs.readFile(.{ .path = "prices.csv", .buffer = &buf });
    try equal("apple,3\npear,2\nplum,6\n", prices);
    const extra = brain.fs.readFile(.{ .path = "extra", .buffer = &buf });
    try std.testing.expectError(error.NotFound, extra);
    // A new push replaces the Hand's edits with the Brain's view.
    const current = try brain.fs.changes(arena, "/repo");
    try checkout.push(current);
    try expect(!try exists(init, checkout.root, "extra"));
    try equal("apple,3\npear,2\nplum,6\n", try readDisk(init, checkout.root, "prices.csv"));
    try equal("total 10\n", try readDisk(init, checkout.root, "report.txt"));
}

// A record never reaches `.git`, writes through a link of the commit, or names another commit.
fn checkRefusals(init: std.process.Init, checkout: *hand.Checkout, scratch: []const u8) !void {
    const hook: hand.Changes = .{
        .files = &.{.{ .path = "/.git/hooks/post-checkout", .data = "x" }},
    };
    try checkout.push(hook);
    try expect(!try exists(init, checkout.root, ".git/hooks/post-checkout"));
    const parent: hand.Changes = .{ .deleted = &.{"/docs/../README.md"} };
    try std.testing.expectError(error.InvalidPath, checkout.push(parent));
    // The commit's `up` links to the checkout's parent directory.
    const escape: hand.Changes = .{ .files = &.{.{ .path = "/up/escaped", .data = "x" }} };
    try std.testing.expectError(error.Escapes, checkout.push(escape));
    try expect(!try exists(init, scratch, "escaped"));
    const stale: hand.Changes = .{ .version = "0123456789abcdef0123456789abcdef01234567" };
    try std.testing.expectError(error.Revision, checkout.push(stale));
}

const total_awk = "{ sum += $2 } END { print \"total\", sum }\n";

// The script the Hand runs: it reads the Brain's prices with the Brain's awk program, writes a
// report, a link and a directory, appends to a moved file and removes a directory.
const check_sh =
    \\set -e
    \\awk -F, -f tools/total.awk prices.csv > report.txt
    \\ln -s report.txt latest
    \\mkdir out && echo ok > out/status
    \\echo 'Run check.sh for the total.' >> manual/guide.md
    \\rm -r notes
    \\
;

// Makes the origin repository with one commit on `main` and returns the commit.
fn seed(init: std.process.Init, origin: []const u8) ![40]u8 {
    const io = init.io;
    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, origin);
    try run(init, origin, &.{ "git", "init", "-q", "-b", "main" });
    var dir = try cwd.openDir(io, origin, .{});
    defer dir.close(io);
    for ([_][2][]const u8{
        .{ "README.md", "# Prices\n" },
        .{ "prices.csv", "apple,3\npear,2\n" },
        .{ "check.sh", check_sh },
        .{ "docs/guide.md", "Read the FAQ.\n" },
        .{ "docs/faq.md", "Q: Why?\n" },
        .{ "notes/draft.md", "draft\n" },
    }) |file| {
        if (std.fs.path.dirname(file[0])) |parent| try dir.createDirPath(io, parent);
        try dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    }
    try dir.setFilePermissions(io, "check.sh", .fromMode(0o755), .{});
    try dir.symLink(io, "..", "up", .{});
    try run(init, origin, &.{ "git", "add", "-A" });
    try run(init, origin, &.{
        "git", "-c",                   "user.name=Zembed", "-c",  "user.email=zembed@example.com",
        "-c",  "commit.gpgsign=false", "commit",           "-qm", "seed",
    });
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const head = try output(init, arena, origin, &.{ "git", "rev-parse", "HEAD" });
    var commit: [40]u8 = undefined;
    @memcpy(&commit, head[0..40]);
    return commit;
}

// Serves GitHub's REST and raw replies from a local repository, so the mount reads real Git
// objects: the commit, its recursive tree, and each blob by path.
const Origin = struct {
    init: std.process.Init,
    path: []const u8,

    const api = "https://api.github.com/repos/wevm/prices/";
    const raw = "https://raw.githubusercontent.com/wevm/prices/";

    fn get(
        context: ?*anyopaque,
        url: []const u8,
        _: []const u8,
        out: *std.Io.Writer,
    ) sdk.Runtime.Filesystem.Failure!u16 {
        const self: *Origin = @ptrCast(@alignCast(context.?));
        var arena_state: std.heap.ArenaAllocator = .init(self.init.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const body = self.answer(arena, url) catch return error.Storage;
        out.writeAll(body orelse return 404) catch return error.Storage;
        return 200;
    }

    fn answer(self: *Origin, arena: std.mem.Allocator, url: []const u8) !?[]const u8 {
        if (std.mem.startsWith(u8, url, api ++ "commits/")) {
            const name = url[api.len + "commits/".len ..];
            const ref = try std.mem.concat(arena, u8, &.{ name, "^{commit}" });
            const argv: []const []const u8 = &.{ "git", "rev-parse", "--verify", ref };
            return try output(self.init, arena, self.path, argv);
        }
        const trees = api ++ "git/trees/";
        if (std.mem.startsWith(u8, url, trees) and std.mem.endsWith(u8, url, "?recursive=1")) {
            return try self.tree(arena, url[trees.len .. url.len - "?recursive=1".len]);
        }
        if (std.mem.startsWith(u8, url, raw)) {
            const rest = url[raw.len..];
            const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
            const path = rest[slash + 1 ..];
            const object = try std.mem.concat(arena, u8, &.{ rest[0..slash], ":", path });
            return try output(self.init, arena, self.path, &.{ "git", "cat-file", "blob", object });
        }
        return null;
    }

    // The Git Trees reply for `commit`, from `git ls-tree`.
    fn tree(self: *Origin, arena: std.mem.Allocator, commit: []const u8) ![]const u8 {
        const argv: []const []const u8 = &.{ "git", "ls-tree", "-r", "-t", "-l", "-z", commit };
        const listed = try output(self.init, arena, self.path, argv);
        var json: std.Io.Writer.Allocating = .init(arena);
        const w = &json.writer;
        try w.writeAll("{\"truncated\":false,\"tree\":[");
        var lines = std.mem.splitScalar(u8, listed, 0);
        var first = true;
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            // Each line reads `mode type sha size\tpath`, and a tree's size is `-`.
            const tab = std.mem.indexOfScalar(u8, line, '\t').?;
            var parts = std.mem.tokenizeScalar(u8, line[0..tab], ' ');
            const mode = parts.next().?;
            const kind = parts.next().?;
            const sha = parts.next().?;
            const size = parts.next().?;
            if (!first) try w.writeAll(",");
            first = false;
            try w.print("{{\"path\":{f},\"mode\":\"{s}\",\"type\":\"{s}\",\"sha\":\"{s}\"", .{
                std.json.fmt(line[tab + 1 ..], .{}), mode, kind, sha,
            });
            if (!std.mem.eql(u8, size, "-")) try w.print(",\"size\":{s}", .{size});
            try w.writeAll("}");
        }
        try w.writeAll("]}");
        return json.written();
    }
};

fn output(
    init: std.process.Init,
    arena: std.mem.Allocator,
    cwd: []const u8,
    argv: []const []const u8,
) ![]u8 {
    const result = try std.process.run(arena, init.io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = init.environ_map,
    });
    if (!result.term.success()) {
        std.log.err("{s}: {s}", .{ argv[0], result.stderr });
        return error.Command;
    }
    return result.stdout;
}

fn run(init: std.process.Init, cwd: []const u8, argv: []const []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    _ = try output(init, arena_state.allocator(), cwd, argv);
}

fn readDisk(init: std.process.Init, root: []const u8, path: []const u8) ![]u8 {
    var dir = try std.Io.Dir.cwd().openDir(init.io, root, .{});
    defer dir.close(init.io);
    return dir.readFileAlloc(init.io, path, init.arena.allocator(), .limited(1 << 20));
}

fn exists(init: std.process.Init, root: []const u8, path: []const u8) !bool {
    var dir = try std.Io.Dir.cwd().openDir(init.io, root, .{});
    defer dir.close(init.io);
    _ = dir.statFile(init.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |e| return e,
    };
    return true;
}
