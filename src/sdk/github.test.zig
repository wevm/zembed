//! Drive `github.zig` through the public `sdk` module against a recorded GitHub: replies written
//! by hand from the REST and raw APIs, with blob SHAs from `git hash-object`.
const std = @import("std");
const sdk = @import("sdk");
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Runtime = sdk.Runtime;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectError = testing.expectError;

const commit = "0123456789abcdef0123456789abcdef01234567";
const api = "https://api.github.com/repos/wevm/demo";
const raw = "https://raw.githubusercontent.com/wevm/demo/" ++ commit;
// `printf 'hi\n' | git hash-object --stdin` and the same for the other blob.
const readme_sha = "45b983be36b73c0788dc9cbcb76cbb80fc7bb057";
const a_sha = "41715495f45f651e6cf7d38f58a3d512abcfa440";
const src_sha = "1111111111111111111111111111111111111111";

const recursive_tree = "{\"sha\":\"2222222222222222222222222222222222222222\",\"truncated\":false,\"tree\":[" ++
    "{\"path\":\"README.md\",\"mode\":\"100644\",\"type\":\"blob\",\"sha\":\"" ++ readme_sha ++ "\",\"size\":3}," ++
    "{\"path\":\"src\",\"mode\":\"040000\",\"type\":\"tree\",\"sha\":\"" ++ src_sha ++ "\"}," ++
    "{\"path\":\"src/a.ts\",\"mode\":\"100644\",\"type\":\"blob\",\"sha\":\"" ++ a_sha ++ "\",\"size\":19}," ++
    "{\"path\":\"vendor\",\"mode\":\"160000\",\"type\":\"commit\",\"sha\":\"" ++ src_sha ++ "\"}]}";

/// Replies by URL, and every URL asked, in order.
const Recorded = struct {
    replies: []const Reply,
    asked: std.ArrayList([]u8) = .empty,
    headers: std.ArrayList(u8) = .empty,

    const Reply = struct { url: []const u8, status: u16 = 200, body: []const u8 };

    fn deinit(self: *Recorded) void {
        for (self.asked.items) |url| gpa.free(url);
        self.asked.deinit(gpa);
        self.headers.deinit(gpa);
    }

    fn fetcher(self: *Recorded) sdk.github.Fetcher {
        return .{ .context = self, .get = get };
    }

    fn get(context: ?*anyopaque, url: []const u8, headers: []const u8, out: *std.Io.Writer) sdk.Runtime.Filesystem.Failure!u16 {
        const self: *Recorded = @ptrCast(@alignCast(context.?));
        self.asked.append(gpa, gpa.dupe(u8, url) catch return error.Storage) catch return error.Storage;
        self.headers.clearRetainingCapacity();
        self.headers.appendSlice(gpa, headers) catch return error.Storage;
        for (self.replies) |reply| if (std.mem.eql(u8, reply.url, url)) {
            out.writeAll(reply.body) catch return error.Storage;
            return reply.status;
        };
        return 404;
    }

    fn expectAsked(self: *Recorded, urls: []const []const u8) !void {
        try expectEqual(urls.len, self.asked.items.len);
        for (urls, self.asked.items) |want, got| try expectEqualStrings(want, got);
    }
};

test "github: create pins the commit, preloads, and each blob loads once" {
    var recorded: Recorded = .{ .replies = &.{
        .{ .url = api ++ "/commits/main", .body = commit ++ "\n" },
        .{ .url = api ++ "/git/trees/" ++ commit ++ "?recursive=1", .body = recursive_tree },
        .{ .url = raw ++ "/src/a.ts", .body = "export const a = 1\n" },
    } };
    defer recorded.deinit();
    var repo = try sdk.github.GitHub.init(gpa, .{ .owner = "wevm", .repo = "demo", .ref = "main", .token = "t0k", .preload = &.{"src/*.ts"} }, recorded.fetcher());
    defer repo.deinit();
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = repo.backend() }} })},
        .cwd = "/repo",
    });
    defer box.deinit();
    // Create pinned the commit, loaded the tree and preloaded the one file the glob matches.
    try recorded.expectAsked(&.{
        api ++ "/commits/main",
        api ++ "/git/trees/" ++ commit ++ "?recursive=1",
        raw ++ "/src/a.ts",
    });
    var buf: [64]u8 = undefined;
    // A submodule has no bytes here, so the listing leaves it out.
    var names = try box.fs.readdir(.{ .path = ".", .buffer = &buf });
    try expectEqualStrings("README.md", names.next().?);
    try expectEqualStrings("src", names.next().?);
    try expectEqual(null, names.next());
    try expectEqualStrings("export const a = 1\n", try box.fs.readFile(.{ .path = "src/a.ts", .buffer = &buf }));
    try expectEqualStrings("export const a = 1\n", try box.fs.readFile(.{ .path = "src/a.ts", .buffer = &buf }));
    try expectError(error.NotFound, box.fs.readFile(.{ .path = "src/missing.ts", .buffer = &buf }));
    try expectError(error.NotDirectory, box.fs.readdir(.{ .path = "README.md", .buffer = &buf }));
    try expectEqual(3, recorded.asked.items.len);
    try testing.expect(std.mem.indexOf(u8, recorded.headers.items, "Authorization: Bearer t0k\n") != null);
    // The mount is read-only, so an edit stays in the overlay and the changes name the commit.
    _ = try box.fs.writeFile(.{ .path = "src/a.ts", .data = "B" });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const changes = try box.fs.changes(arena.allocator(), "/repo");
    try expectEqualStrings(commit, changes.version.?);
    try expectEqual(1, changes.files.len);
    try expectEqualStrings("/src/a.ts", changes.files[0].path);
    try expectEqual(3, recorded.asked.items.len);
}

test "github: a truncated tree loads one directory at a time" {
    const root = "{\"sha\":\"" ++ commit ++ "\",\"truncated\":false,\"tree\":[" ++
        "{\"path\":\"src\",\"type\":\"tree\",\"sha\":\"" ++ src_sha ++ "\"}]}";
    const src = "{\"sha\":\"" ++ src_sha ++ "\",\"truncated\":false,\"tree\":[" ++
        "{\"path\":\"a.ts\",\"type\":\"blob\",\"sha\":\"" ++ a_sha ++ "\",\"size\":19}]}";
    var recorded: Recorded = .{ .replies = &.{
        .{ .url = api ++ "/git/trees/" ++ commit ++ "?recursive=1", .body = "{\"truncated\":true,\"tree\":[]}" },
        .{ .url = api ++ "/git/trees/" ++ commit, .body = root },
        .{ .url = api ++ "/git/trees/" ++ src_sha, .body = src },
        .{ .url = raw ++ "/src/a.ts", .body = "export const a = 1\n" },
    } };
    defer recorded.deinit();
    // A 40-digit ref is the commit, so no request resolves it.
    var repo = try sdk.github.GitHub.init(gpa, .{ .owner = "wevm", .repo = "demo", .ref = commit }, recorded.fetcher());
    defer repo.deinit();
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = repo.backend() }} })},
    });
    defer box.deinit();
    var buf: [64]u8 = undefined;
    try expectEqualStrings("export const a = 1\n", try box.fs.readFile(.{ .path = "/repo/src/a.ts", .buffer = &buf }));
    var names = try box.fs.readdir(.{ .path = "/repo/src", .buffer = &buf });
    try expectEqualStrings("a.ts", names.next().?);
    try expectEqual(null, names.next());
    try recorded.expectAsked(&.{
        api ++ "/git/trees/" ++ commit ++ "?recursive=1",
        api ++ "/git/trees/" ++ commit,
        api ++ "/git/trees/" ++ src_sha,
        raw ++ "/src/a.ts",
    });
}

test "github: refuses a blob whose SHA differs and maps GitHub's statuses" {
    var recorded: Recorded = .{ .replies = &.{
        .{ .url = api ++ "/git/trees/" ++ commit ++ "?recursive=1", .body = recursive_tree },
        .{ .url = raw ++ "/src/a.ts", .body = "export const b = 1\n" },
        .{ .url = raw ++ "/README.md", .status = 403, .body = "rate limited" },
    } };
    defer recorded.deinit();
    var repo = try sdk.github.GitHub.init(gpa, .{ .owner = "wevm", .repo = "demo", .ref = commit }, recorded.fetcher());
    defer repo.deinit();
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = repo.backend() }} })},
    });
    defer box.deinit();
    var buf: [64]u8 = undefined;
    // Same size, other bytes: only the blob SHA tells them apart.
    try expectError(error.Storage, box.fs.readFile(.{ .path = "/repo/src/a.ts", .buffer = &buf }));
    try expectError(error.Denied, box.fs.readFile(.{ .path = "/repo/README.md", .buffer = &buf }));
    var missing: Recorded = .{ .replies = &.{} };
    defer missing.deinit();
    var gone = try sdk.github.GitHub.init(gpa, .{ .owner = "wevm", .repo = "gone" }, missing.fetcher());
    defer gone.deinit();
    // Create pins the commit, so a missing repository fails it.
    try expectError(error.NotFound, Runtime.create(gpa, io, .{
        .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/gone", .backend = gone.backend() }} })},
    }));
    try missing.expectAsked(&.{"https://api.github.com/repos/wevm/gone/commits/HEAD"});
}

// A repository that git built, with GitHub's replies for it. HEAD~1 is a signed merge, the
// commit after it has a `change-id` header that the API leaves out, and each time zone differs.
const pinned = "https://raw.githubusercontent.com/wevm/demo/6808fbda8b483b37e3c99b654f1ce0e50dd9e123";
const history = [_]Recorded.Reply{
    .{ .url = api ++ "/git/trees/6808fbda8b483b37e3c99b654f1ce0e50dd9e123?recursive=1", .body =
    \\{"tree":[
    \\{"path":"README.md","mode":"100644","type":"blob",
    \\"sha":"fc72a5c1094e203eefcd1c710f060957ebbbaac4","size":7},
    \\{"path":"lib","mode":"120000","type":"blob",
    \\"sha":"e8310385c56dc4bbe379f43400f3181f6a59f260","size":3},
    \\{"path":"run.sh","mode":"100755","type":"blob",
    \\"sha":"8b2fe5434fec16870a71cd8b272c7fcf6d352536","size":8},
    \\{"path":"src","mode":"040000","type":"tree",
    \\"sha":"bc33af4c8afe1c52f98d2adf34e2e4541ceda491"},
    \\{"path":"src/a.ts","mode":"100644","type":"blob",
    \\"sha":"d14600f98dd52750ff30d32fd1c0a878099b2f43","size":19},
    \\{"path":"src/b.ts","mode":"100644","type":"blob",
    \\"sha":"2e9a7c1c293ee8abc264b364d0ec940f09d7fc87","size":19},
    \\{"path":"vendor","mode":"160000","type":"commit",
    \\"sha":"1111111111111111111111111111111111111111"}
    \\]}
    },
    .{ .url = api ++ "/commits?sha=6808fbda8b483b37e3c99b654f1ce0e50dd9e123&per_page=3&page=1", .body =
    \\[
    \\{"sha":"6808fbda8b483b37e3c99b654f1ce0e50dd9e123","commit":{"author":{"name":"Ann",
    \\"email":"ann@example.com","date":"2023-11-14T22:20:00Z"},"committer":{"name":"Ann",
    \\"email":"ann@example.com","date":"2023-11-14T22:20:00Z"},"message":"Raise a",
    \\"tree":{"sha":"ea03e316abe42d6ba7fdff710f5b5e35550a0aac"},
    \\"verification":{"payload":null,"signature":null}},
    \\"parents":[{"sha":"78563f484425500bdd311ca08789a6a1cd357cbc"}]},
    \\{"sha":"78563f484425500bdd311ca08789a6a1cd357cbc","commit":{"author":{"name":"Ann",
    \\"email":"ann@example.com","date":"2023-11-14T22:18:20Z"},"committer":{"name":"GitHub",
    \\"email":"noreply@github.com","date":"2023-11-14T22:18:20Z"},
    \\"message":"Merge the script","tree":{"sha":"2359924bfaa3690ff442667602518cec1afe6537"},
    \\"verification":{"payload":"tree 2359924bfaa3690ff442667602518cec1afe6537\nparent e4a057f2f235df1b7cde32d63d32fdad020aaeb5\nparent 7084bc52c22f425b991d589c9052e8a4d7115563\nauthor Ann <ann@example.com> 1700000300 +0530\ncommitter GitHub <noreply@github.com> 1700000300 +0530\n\nMerge the script\n","signature":"-----BEGIN PGP SIGNATURE-----\n\niQfake\n-----END PGP SIGNATURE-----\n"}},"parents":[{"sha":"e4a057f2f235df1b7cde32d63d32fdad020aaeb5"},{"sha":"7084bc52c22f425b991d589c9052e8a4d7115563"}]},
    \\{"sha":"e4a057f2f235df1b7cde32d63d32fdad020aaeb5","commit":{"author":{"name":"Bo",
    \\"email":"bo@example.com","date":"2023-11-14T22:16:40Z"},"committer":{"name":"Ann",
    \\"email":"ann@example.com","date":"2023-11-14T22:17:40Z"},
    \\"message":"Add b\n\nIt holds two.",
    \\"tree":{"sha":"efd6edbdea5da546e76f4897a75af875ccf74483"},
    \\"verification":{"payload":null,"signature":null}},
    \\"parents":[{"sha":"1735412823f378f4b51d62644ddb3de3b98a64e1"}]}
    \\]
    },
    .{ .url = api ++ "/commits?per_page=1&sha=7084bc52c22f425b991d589c9052e8a4d7115563", .body =
    \\[{"sha":"7084bc52c22f425b991d589c9052e8a4d7115563","commit":{
    \\"author":{"name":"Bo","email":"bo@example.com","date":"2023-11-14T22:15:00Z"},
    \\"committer":{"name":"Bo","email":"bo@example.com","date":"2023-11-14T22:15:00Z"},
    \\"message":"Add a script","tree":{"sha":"e64a9f372505fc8e5aa4ec65a5a1bbe5493692bc"},
    \\"verification":{"payload":null,"signature":null}},
    \\"parents":[{"sha":"1735412823f378f4b51d62644ddb3de3b98a64e1"}]}]
    },
    .{ .url = api ++ "/commits?per_page=1&sha=1735412823f378f4b51d62644ddb3de3b98a64e1", .body =
    \\[{"sha":"1735412823f378f4b51d62644ddb3de3b98a64e1","commit":{
    \\"author":{"name":"Ann","email":"ann@example.com","date":"2023-11-14T22:13:20Z"},
    \\"committer":{"name":"Ann","email":"ann@example.com","date":"2023-11-14T22:13:20Z"},
    \\"message":"Start","tree":{"sha":"94b0c5bca075b7f3484f7b892eafca4956eabbcf"},
    \\"verification":{"payload":null,"signature":null}},"parents":[]}]
    },
    .{ .url = api ++ "/git/trees/2359924bfaa3690ff442667602518cec1afe6537", .body =
    \\{"tree":[
    \\{"path":"README.md","mode":"100644","type":"blob",
    \\"sha":"fc72a5c1094e203eefcd1c710f060957ebbbaac4","size":7},
    \\{"path":"run.sh","mode":"100755","type":"blob",
    \\"sha":"8b2fe5434fec16870a71cd8b272c7fcf6d352536","size":8},
    \\{"path":"src","mode":"040000","type":"tree",
    \\"sha":"4320235fe974621583951157bc775f66cce3c8cd"}
    \\]}
    },
    .{ .url = api ++ "/git/trees/4320235fe974621583951157bc775f66cce3c8cd", .body =
    \\{"tree":[
    \\{"path":"a.ts","mode":"100644","type":"blob",
    \\"sha":"41715495f45f651e6cf7d38f58a3d512abcfa440","size":19},
    \\{"path":"b.ts","mode":"100644","type":"blob",
    \\"sha":"2e9a7c1c293ee8abc264b364d0ec940f09d7fc87","size":19}
    \\]}
    },
    .{ .url = api ++ "/git/trees/7852b8ae2b8ef113cb026e4c03eb0a1c5c24fa92", .body =
    \\{"tree":[
    \\{"path":"a.ts","mode":"100644","type":"blob",
    \\"sha":"41715495f45f651e6cf7d38f58a3d512abcfa440","size":19}
    \\]}
    },
    .{ .url = api ++ "/git/trees/94b0c5bca075b7f3484f7b892eafca4956eabbcf", .body =
    \\{"tree":[
    \\{"path":"README.md","mode":"100644","type":"blob",
    \\"sha":"fc72a5c1094e203eefcd1c710f060957ebbbaac4","size":7},
    \\{"path":"src","mode":"040000","type":"tree",
    \\"sha":"7852b8ae2b8ef113cb026e4c03eb0a1c5c24fa92"}
    \\]}
    },
    .{ .url = api ++ "/git/trees/e64a9f372505fc8e5aa4ec65a5a1bbe5493692bc", .body =
    \\{"tree":[
    \\{"path":"README.md","mode":"100644","type":"blob",
    \\"sha":"fc72a5c1094e203eefcd1c710f060957ebbbaac4","size":7},
    \\{"path":"run.sh","mode":"100755","type":"blob",
    \\"sha":"8b2fe5434fec16870a71cd8b272c7fcf6d352536","size":8},
    \\{"path":"src","mode":"040000","type":"tree",
    \\"sha":"7852b8ae2b8ef113cb026e4c03eb0a1c5c24fa92"}
    \\]}
    },
    .{ .url = api ++ "/git/trees/efd6edbdea5da546e76f4897a75af875ccf74483", .body =
    \\{"tree":[
    \\{"path":"README.md","mode":"100644","type":"blob",
    \\"sha":"fc72a5c1094e203eefcd1c710f060957ebbbaac4","size":7},
    \\{"path":"src","mode":"040000","type":"tree",
    \\"sha":"4320235fe974621583951157bc775f66cce3c8cd"}
    \\]}
    },
    .{ .url = api ++ "/git/blobs/41715495f45f651e6cf7d38f58a3d512abcfa440", .body = "export const a = 1\n" },
    .{ .url = pinned ++ "/README.md", .body = "# demo\n" },
    .{ .url = pinned ++ "/run.sh", .body = "echo hi\n" },
    .{ .url = pinned ++ "/src/a.ts", .body = "export const a = 3\n" },
    .{ .url = pinned ++ "/src/b.ts", .body = "export const b = 2\n" },
    .{ .url = pinned ++ "/lib", .body = "src" },
};

/// Runs a shell script in `/repo` and compares its output with git's.
fn expectShell(box: *Runtime, source: []const u8, expected: []const u8) !void {
    const script = try gpa.print("cd /repo\n{s}", .{source});
    defer gpa.free(script);
    var run = try box.sh.exec(script);
    defer run.deinit();
    try expectEqualStrings("", run.stderr);
    try expectEqualStrings(expected, run.stdout);
}

test "github: history serves git a lazy repository" {
    var recorded: Recorded = .{ .replies = &history };
    defer recorded.deinit();
    const options: sdk.github.Options = .{ .owner = "wevm", .repo = "demo", .ref = "6808fbda8b483b37e3c99b654f1ce0e50dd9e123", .history = 3 };
    var repo = try sdk.github.GitHub.init(gpa, options, recorded.fetcher());
    defer repo.deinit();
    var memory = try sdk.stores.memory(gpa, io);
    defer memory.deinit();
    const mounts: []const Runtime.Filesystem.Mount = &.{.{ .path = "/repo", .backend = repo.backend() }};
    const create: Runtime.Create = .{
        .store = &memory,
        .tools = &.{ sdk.fs(.{ .mounts = mounts }), sdk.sh() },
    };
    {
        var box = try Runtime.create(gpa, io, create);
        defer box.deinit();
        // Status compares names, so it reads no file.
        try expectShell(&box, "git status --short; git ls-files",
            \\README.md
            \\lib
            \\run.sh
            \\src/a.ts
            \\src/b.ts
            \\vendor
            \\
        );
        try recorded.expectAsked(&.{ history[0].url, history[1].url });
        // Only the two parents outside the list load. A signed commit, a pair of zones and a
        // missing last newline each keep the commit's own bytes, which the times show.
        try expectShell(&box, "git log --format='%H %ad %an: %s' --date=iso",
            \\6808fbda8b483b37e3c99b654f1ce0e50dd9e123 2023-11-14 22:20:00 +0000 Ann: Raise a
            \\78563f484425500bdd311ca08789a6a1cd357cbc 2023-11-15 03:48:20 +0530 Ann: Merge the script
            \\e4a057f2f235df1b7cde32d63d32fdad020aaeb5 2023-11-15 09:16:40 +1100 Bo: Add b
            \\7084bc52c22f425b991d589c9052e8a4d7115563 2023-11-14 23:15:00 +0100 Bo: Add a script
            \\1735412823f378f4b51d62644ddb3de3b98a64e1 2023-11-14 22:13:20 +0000 Ann: Start
            \\
        );
        try expectEqual(4, recorded.asked.items.len);
        // The merge's two trees and three blobs load, and no file that both commits share.
        try expectShell(&box, "git diff HEAD~1 HEAD",
            \\diff --git a/lib b/lib
            \\new file mode 120000
            \\index 0000000..e831038
            \\--- /dev/null
            \\+++ b/lib
            \\@@ -0,0 +1 @@
            \\+src
            \\\ No newline at end of file
            \\diff --git a/src/a.ts b/src/a.ts
            \\index 4171549..d14600f 100644
            \\--- a/src/a.ts
            \\+++ b/src/a.ts
            \\@@ -1 +1 @@
            \\-export const a = 1
            \\+export const a = 3
            \\diff --git a/vendor b/vendor
            \\new file mode 160000
            \\index 0000000..1111111
            \\--- /dev/null
            \\+++ b/vendor
            \\@@ -0,0 +1 @@
            \\+Subproject commit 1111111111111111111111111111111111111111
            \\
        );
        try expectEqual(9, recorded.asked.items.len);
        // Git gave the new commit this name, so every tree and the parent match its own.
        try expectShell(&box,
            \\export GIT_AUTHOR_NAME=Cy GIT_AUTHOR_EMAIL=cy@example.com GIT_AUTHOR_DATE='1700000500 +0000'
            \\export GIT_COMMITTER_NAME=Cy GIT_COMMITTER_EMAIL=cy@example.com GIT_COMMITTER_DATE='1700000500 +0000'
            \\echo 'export const a = 4' > src/a.ts
            \\echo note > notes.txt
            \\git status --short
            \\git add -A
            \\git commit -qm 'Raise a again'
            \\git status --short
            \\git rev-parse HEAD
        ,
            \\ M src/a.ts
            \\?? notes.txt
            \\91ef63df6bd1bfc832feb81e53411e2ac58bc014
            \\
        );
        try expectEqual(9, recorded.asked.items.len);
        // A stash rewrites only the file it holds, so the record names no other work tree file.
        try expectShell(&box,
            \\export GIT_COMMITTER_NAME=Cy GIT_COMMITTER_EMAIL=cy@example.com GIT_AUTHOR_NAME=Cy GIT_AUTHOR_EMAIL=cy@example.com
            \\echo more >> notes.txt && git stash -q && cat notes.txt && git status --short
        , "note\n");
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const changes = try box.fs.changes(arena.allocator(), "/repo");
        for (changes.files) |file| if (!std.mem.startsWith(u8, file.path, "/.git/")) {
            const edited = std.mem.eql(u8, file.path, "/notes.txt") or std.mem.eql(u8, file.path, "/src/a.ts");
            try testing.expect(edited);
        };
        try expectEqual(9, recorded.asked.items.len);
    }
    // A new owner with a new backend finds the commit in the store and the rest on GitHub.
    var again = try sdk.github.GitHub.init(gpa, options, recorded.fetcher());
    defer again.deinit();
    var next = try Runtime.restore(gpa, io, .{
        .store = &memory,
        .tools = &.{ sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = again.backend() }} }), sdk.sh() },
    });
    defer next.deinit();
    try expectShell(&next, "git log --oneline -2; git show HEAD~2:src/a.ts",
        \\91ef63d Raise a again
        \\6808fbd Raise a
        \\export const a = 1
        \\
    );
}

test "github: a mount without history is no repository" {
    var recorded: Recorded = .{ .replies = &history };
    defer recorded.deinit();
    var repo = try sdk.github.GitHub.init(gpa, .{ .owner = "wevm", .repo = "demo", .ref = "6808fbda8b483b37e3c99b654f1ce0e50dd9e123" }, recorded.fetcher());
    defer repo.deinit();
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = repo.backend() }} }), sdk.sh() },
    });
    defer box.deinit();
    try expectShell(&box, "test -e .git || echo none", "none\n");
    // The new repository lacks the blobs that the mount can name, so staging stores them.
    try expectShell(&box, "git init -q && git add README.md && git -c user.name=Cy -c user.email=cy@example.com commit -qm a && git show HEAD:README.md",
        \\# demo
        \\
    );
}

test "github: history ends at the parents of the listed commits" {
    const page =
        \\[{"sha":"6808fbda8b483b37e3c99b654f1ce0e50dd9e123","commit":{"author":{"name":"Ann",
        \\"email":"ann@example.com","date":"2023-11-14T22:20:00Z"},"committer":{"name":"Ann",
        \\"email":"ann@example.com","date":"2023-11-14T22:20:00Z"},"message":"Raise a",
        \\"tree":{"sha":"ea03e316abe42d6ba7fdff710f5b5e35550a0aac"}},
        \\"parents":[{"sha":"78563f484425500bdd311ca08789a6a1cd357cbc"}]}]
    ;
    // The merge names two parents, which no reply holds, so a walk past it fails.
    const merge =
        \\[{"sha":"78563f484425500bdd311ca08789a6a1cd357cbc","commit":{
        \\"author":{"name":"Ann","email":"ann@example.com","date":"2023-11-14T22:18:20Z"},
        \\"committer":{"name":"GitHub","email":"noreply@github.com","date":"2023-11-14T22:18:20Z"},
        \\"message":"Merge the script","tree":{"sha":"2359924bfaa3690ff442667602518cec1afe6537"}},
        \\"parents":[{"sha":"e4a057f2f235df1b7cde32d63d32fdad020aaeb5"},
        \\{"sha":"7084bc52c22f425b991d589c9052e8a4d7115563"}]}]
    ;
    var recorded: Recorded = .{ .replies = &.{
        history[0],
        .{ .url = api ++ "/commits?sha=6808fbda8b483b37e3c99b654f1ce0e50dd9e123&per_page=1&page=1", .body = page },
        .{ .url = api ++ "/commits?per_page=1&sha=78563f484425500bdd311ca08789a6a1cd357cbc", .body = merge },
    } };
    defer recorded.deinit();
    var repo = try sdk.github.GitHub.init(gpa, .{ .owner = "wevm", .repo = "demo", .ref = "6808fbda8b483b37e3c99b654f1ce0e50dd9e123", .history = 1 }, recorded.fetcher());
    defer repo.deinit();
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = repo.backend() }} }), sdk.sh() },
    });
    defer box.deinit();
    try expectShell(&box, "cat .git/shallow && git log --format=%s",
        \\78563f484425500bdd311ca08789a6a1cd357cbc
        \\Raise a
        \\Merge the script
        \\
    );
    try expectEqual(3, recorded.asked.items.len);
}

test "github: git compares a file past the read limit by its name" {
    // `git mktree` named the tree, whose one file is a byte longer than a volume reads.
    var recorded: Recorded = .{ .replies = &.{
        .{ .url = api ++ "/git/trees/6808fbda8b483b37e3c99b654f1ce0e50dd9e123?recursive=1", .body =
        \\{"tree":[{"path":"big.c","mode":"100644","type":"blob",
        \\"sha":"8b2fe5434fec16870a71cd8b272c7fcf6d352536","size":16777217}]}
        },
        .{ .url = api ++ "/commits?sha=6808fbda8b483b37e3c99b654f1ce0e50dd9e123&per_page=1&page=1", .body =
        \\[{"sha":"6808fbda8b483b37e3c99b654f1ce0e50dd9e123","commit":{"author":{"name":"Ann",
        \\"email":"ann@example.com","date":"2023-11-14T22:20:00Z"},"committer":{"name":"Ann",
        \\"email":"ann@example.com","date":"2023-11-14T22:20:00Z"},"message":"Add big",
        \\"tree":{"sha":"75871976d5feb4ef46dc60bdeccb937c1878a3df"}},"parents":[]}]
        },
    } };
    defer recorded.deinit();
    var repo = try sdk.github.GitHub.init(gpa, .{ .owner = "wevm", .repo = "demo", .ref = "6808fbda8b483b37e3c99b654f1ce0e50dd9e123", .history = 1 }, recorded.fetcher());
    defer repo.deinit();
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = repo.backend() }} }), sdk.sh() },
    });
    defer box.deinit();
    // A deletion here would reach the next commit through `git add -A`. The read asks for nothing.
    try expectShell(&box, "echo hi > a.txt; git add -A; git status --short; cat big.c 2> /dev/null || echo refused",
        \\A  a.txt
        \\refused
        \\
    );
    try expectEqual(2, recorded.asked.items.len);
}

/// The replies of a repository whose one commit GitHub signed over `payload`, and its name.
const Signed = struct {
    oid: [40]u8,
    replies: [2]Recorded.Reply,

    fn of(arena: std.mem.Allocator, payload: []const u8) !Signed {
        const split = std.mem.indexOf(u8, payload, "\n\n").?;
        const text = try arena.print("{s}\ngpgsig SIG{s}", .{ payload[0..split], payload[split..] });
        const object = try arena.print("commit {d}\x00{s}", .{ text.len, text });
        var sum: [20]u8 = undefined;
        std.crypto.hash.Sha1.hash(object, &sum, .{});
        const oid = std.fmt.bytesToHex(sum, .lower);
        const page =
            \\[{{"sha":"{s}","commit":{{"author":{{"date":"2023-11-14T22:20:00Z"}},
            \\"committer":{{"date":"2023-11-14T22:20:00Z"}},"message":"m",
            \\"tree":{{"sha":"1111111111111111111111111111111111111111"}},
            \\"verification":{{"payload":{f},"signature":"SIG"}}}},"parents":[]}}]
        ;
        return .{ .oid = oid, .replies = .{
            .{
                .url = try arena.print(api ++ "/git/trees/{s}?recursive=1", .{&oid}),
                .body = "{\"tree\":[]}",
            },
            .{
                .url = try arena.print(api ++ "/commits?sha={s}&per_page=1&page=1", .{&oid}),
                .body = try arena.print(page, .{ &oid, std.json.fmt(payload, .{}) }),
            },
        } };
    }
};

test "github: history refuses a signed payload that is no commit" {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const tree = "tree 1111111111111111111111111111111111111111\n";
    for ([_][]const u8{ "note\n\nm", tree ++ "parent main\n\nm" }) |payload| {
        const signed: Signed = try .of(scratch.allocator(), payload);
        var recorded: Recorded = .{ .replies = &signed.replies };
        defer recorded.deinit();
        var repo = try sdk.github.GitHub.init(gpa, .{
            .owner = "wevm",
            .repo = "demo",
            .ref = &signed.oid,
            .history = 1,
        }, recorded.fetcher());
        defer repo.deinit();
        try expectError(error.Storage, Runtime.create(gpa, io, .{
            .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = repo.backend() }} })},
        }));
    }
}

test "github: history refuses a page longer than it asked for" {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var page: std.ArrayList(u8) = .empty;
    for (0..101) |i| try page.print(arena,
        \\{c}{{"sha":"{x:0>40}","commit":{{"author":{{"date":"2023-11-14T22:20:00Z"}},
        \\"committer":{{"date":"2023-11-14T22:20:00Z"}},"message":"m",
        \\"tree":{{"sha":"1111111111111111111111111111111111111111"}}}},"parents":[]}}
    , .{ @as(u8, if (i == 0) '[' else ','), i });
    try page.append(arena, ']');
    const head: *const [40]u8 = &@as([40]u8, @splat('0'));
    var recorded: Recorded = .{ .replies = &.{
        .{ .url = api ++ "/git/trees/" ++ head ++ "?recursive=1", .body = "{\"tree\":[]}" },
        .{ .url = api ++ "/commits?sha=" ++ head ++ "&per_page=100&page=1", .body = page.items },
    } };
    defer recorded.deinit();
    var repo = try sdk.github.GitHub.init(gpa, .{
        .owner = "wevm",
        .repo = "demo",
        .ref = head,
        .history = 250,
    }, recorded.fetcher());
    defer repo.deinit();
    try expectError(error.Storage, Runtime.create(gpa, io, .{
        .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = repo.backend() }} })},
    }));
}

test "github: a refused tree leaves no file for the next one to repeat" {
    const url = api ++ "/git/trees/" ++ commit ++ "?recursive=1";
    const bad = recursive_tree[0 .. recursive_tree.len - 2] ++
        ",{\"path\":\"z\",\"type\":\"blob\",\"sha\":\"short\"}]}";
    var recorded: Recorded = .{ .replies = &.{.{ .url = url, .body = bad }} };
    defer recorded.deinit();
    var repo = try sdk.github.GitHub.init(
        gpa,
        .{ .owner = "wevm", .repo = "demo", .ref = commit },
        recorded.fetcher(),
    );
    defer repo.deinit();
    const tools: []const Runtime.Tool = &.{
        sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = repo.backend() }} }), sdk.sh(),
    };
    try expectError(error.Storage, Runtime.create(gpa, io, .{ .tools = tools }));
    recorded.replies = &.{.{ .url = url, .body = recursive_tree }};
    var box = try Runtime.create(gpa, io, .{ .tools = tools });
    defer box.deinit();
    try expectShell(&box, "ls . src",
        \\.:
        \\README.md
        \\src
        \\
        \\src:
        \\a.ts
        \\
    );
}
