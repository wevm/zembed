//! A read-only backend that serves one GitHub repository at a pinned commit. The library pins
//! the commit, loads the file list, checks each blob and serves `.git`. The host performs each
//! GET through a `Fetcher`.
const std = @import("std");
const core = @import("core.zig");
const Runtime = @import("runtime.zig").Runtime;
const Filesystem = Runtime.Filesystem;
const Failure = Filesystem.Failure;
const Allocator = std.mem.Allocator;

/// Performs one HTTP GET for the backend.
pub const Fetcher = struct {
    context: ?*anyopaque = null,
    /// Requests `url` with `headers`, one `Name: value` line each, writes the body to `out`
    /// and returns the HTTP status. A fetcher that waits on its host fails with `Pending`.
    get: *const fn (?*anyopaque, []const u8, []const u8, *std.Io.Writer) Failure!u16,
};

/// The repository and revision to serve.
pub const Options = struct {
    owner: []const u8,
    repo: []const u8,
    /// A branch, tag or commit. `HEAD` names the default branch.
    ref: []const u8 = "HEAD",
    /// A token for private repositories and the higher rate limit, sent as a bearer token.
    token: ?[]const u8 = null,
    /// Globs relative to the repository root whose files `Files.prepare` loads, for
    /// synchronous readers. After a truncated tree, they match only the root's entries.
    preload: []const []const u8 = &.{},
    /// The newest commits that `.git` holds, at most 1000. Zero serves no `.git`.
    history: u32 = 0,
};

/// One repository for one runtime, which borrows it until the runtime's deinit.
pub const GitHub = struct {
    options: Options,
    fetcher: Fetcher,

    /// Borrows `options` until a runtime that mounts the backend exists, and `fetcher` until
    /// that runtime's deinit.
    pub fn init(gpa: Allocator, options: Options, fetcher: Fetcher) Allocator.Error!GitHub {
        _ = gpa;
        return .{ .options = options, .fetcher = fetcher };
    }

    pub fn deinit(self: *GitHub) void {
        self.* = undefined;
    }

    /// The backend to mount. Only a runtime reads it, since the library serves the files.
    pub fn backend(self: *GitHub) Filesystem.Backend {
        return .{ .context = self, .read = read, .list = list, .stat = stat };
    }

    /// The repository behind `backend`, or null for a backend of the host's own.
    pub fn of(served: Filesystem.Backend) ?*GitHub {
        if (served.read != &read) return null;
        return @ptrCast(@alignCast(served.context.?));
    }

    // The library never calls these, since it serves the mount itself.
    fn read(_: ?*anyopaque, _: []const u8, _: *std.Io.Writer) Failure!void {
        return error.Storage;
    }
    fn list(_: ?*anyopaque, _: []const u8, _: *Filesystem.Entries) Failure!void {
        return error.Storage;
    }
    fn stat(_: ?*anyopaque, _: []const u8) Failure!Filesystem.Stat {
        return error.Storage;
    }
};
