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
