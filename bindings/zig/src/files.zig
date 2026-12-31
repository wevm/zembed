//! One view's private files. A read copies once, into the caller's buffer. The calls without a
//! binary form cross as the JSON that guests send.
const std = @import("std");
const core = @import("core.zig");
const host = @import("host.zig");
const json = @import("json.zig");
const live = @import("live.zig");
const zembed = @import("root.zig");
const c = core.c;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Admission = zembed.Runtime.Admission;

/// Paths borrow from the owner until deinit. Read bytes borrow from the caller's buffer.
pub const Files = struct {
    view: host.Link,

    pub const Version = struct { machine: [16]u8, revision: u32 };
    pub const File = struct {
        path: []const u8,
        version: Version,
        start_byte: u32,
        end_byte: u32,
        whole: bool,
    };
    pub const Text = struct {
        file: File,
        text: []const u8,
        start_line: u32,
        line_count: u32,
        truncated: bool = false,
    };
    pub const Commit = union(enum) {
        committed: struct { paths: [1][]const u8, version: Version },
        conflict,
        no_match,
        ambiguous,
    };
    pub const Read = struct { path: []const u8, offset: u64 = 0, buffer: []u8 };
    pub const Lines = struct {
        path: []const u8,
        start_line: u32 = 1,
        line_count: u32 = std.math.maxInt(u32),
        buffer: []u8,
    };
    pub const Write = struct {
        path: []const u8,
        data: []const u8,
        mode: enum { create, replace, upsert } = .upsert,
    };
    pub const WriteText = struct {
        target: union(enum) { path: []const u8, file: File },
        text: []const u8,
    };
    /// Identifies an edit across retries on a stored runtime.
    pub const Request = struct { stream: []const u8, sequence: u32 };
    pub const Edit = struct {
        file: File,
        request: ?Request = null,
        old_text: []const u8,
        new_text: []const u8,
        replace_all: bool = false,
    };
    pub const Path = struct { path: []const u8 };
    /// Node's `Stats` fields. Times are milliseconds since the Unix epoch.
    pub const Stat = struct {
        size: u32,
        type: enum { file, directory, symlink },
        /// The `st_mode` type and permission bits, such as `0o100644`.
        mode: u32,
        nlink: u32,
        uid: u32,
        gid: u32,
        atime_ms: f64,
        mtime_ms: f64,
        ctime_ms: f64,
        birthtime_ms: f64,
    };
    pub const Chmod = struct { path: []const u8, mode: u32 };
    pub const Chown = struct { path: []const u8, uid: u32, gid: u32 };
    pub const Utimes = struct { path: []const u8, atime_ms: f64, mtime_ms: f64 };
    /// Node's `symlink(target, path)`: `path` names the new link.
    pub const Symlink = struct { target: []const u8, path: []const u8 };
    pub const Readlink = struct { path: []const u8, buffer: []u8 };
    /// Node's `link(existingPath, newPath)`: `dest` names the new hard link.
    pub const HardLink = struct { path: []const u8, dest: []const u8 };
    pub const List = struct { path: []const u8, buffer: []u8 };
    pub const NamesIterator = std.mem.TokenIterator(u8, .scalar);
    pub const Directory = struct { path: []const u8, recursive: bool = false };
    pub const Remove = struct { path: []const u8, recursive: bool = false, force: bool = false };
    pub const Rename = struct { path: []const u8, dest: []const u8 };
    pub const CopyFile = struct { path: []const u8, dest: []const u8, exclusive: bool = false };
    pub const Copy = struct {
        path: []const u8,
        dest: []const u8,
        recursive: bool = false,
        force: bool = true,
    };
    pub const Truncate = struct { path: []const u8, length: u32 = 0 };

    /// One read-only mount's edits, from `changes` or for `apply`.
    pub const Changes = struct {
        /// Each file the overlay wrote, with its bytes and permission bits.
        files: []const Changes.File = &.{},
        /// Each directory the overlay made that the backend lacks.
        directories: []const []const u8 = &.{},
        /// Each path the overlay removed from the backend's view, with everything below it.
        deleted: []const []const u8 = &.{},
        /// Each symbolic link the overlay made, with its target.
        links: []const Changes.Link = &.{},
        /// Each directory whose permission bits differ from the backend's, or from 0o755 for a
        /// directory the overlay made.
        modes: []const Mode = &.{},
        /// Each directory a rename moved: the overlay shows the backend's `from` at `to`.
        moved: []const Move = &.{},
        /// The revision the backend serves when the edits were read, or null.
        version: ?[]const u8 = null,

        pub const File = struct { path: []const u8, data: []const u8, mode: u32 = 0o644 };
        pub const Link = struct { path: []const u8, target: []const u8 };
        pub const Mode = struct { path: []const u8, mode: u32 };
        pub const Move = struct { from: []const u8, to: []const u8 };
    };

    /// One Hand's edits and the record of the mount it started from.
    pub const Apply = struct {
        /// The Hand's `changes`, read from its own runtime.
        changes: Changes,
        /// The record the Hand started from, as `changes` returned it here.
        base: Changes,
    };
    /// The outcome of `apply`. The arena owns every slice.
    pub const Applied = struct {
        status: enum { committed, conflict },
        /// The paths that changed, or the paths that both sides changed differently.
        /// A conflict over the backend's revision lists none.
        paths: []const []const u8,
        /// The backend's revision, as `changes` reports it.
        version: ?[]const u8 = null,
    };

    // A caller's buffer that the library fills once, with the exact length it asks for.
    const Window = struct {
        buffer: []u8,
        full: bool = false,

        fn allocate(context: ?*anyopaque, len: u32) callconv(.c) [*c]u8 {
            const window: *Window = @ptrCast(@alignCast(context.?));
            if (len <= window.buffer.len) return window.buffer.ptr;
            window.full = true;
            return null;
        }

        fn reserve(window: *Window) c.zembed_reserve {
            return .{ .context = window, .allocate = allocate };
        }

        fn check(window: *const Window, status: i32) Admission!void {
            if (window.full) return error.Limit;
            return core.check(Admission, error.Storage, status);
        }
    };

    fn open(self: *const Files) Admission!*c.zembed_runtime {
        const raw = try self.view.acquire();
        errdefer self.view.release();
        // An answer that landed since the last call lets a waiting call go on.
        try self.view.shared.reload();
        return raw;
    }

    // Runs one call in its JSON form. `arena` owns the reply.
    fn call(self: *const Files, arena: Allocator, action: []const u8, input: anytype) Admission![]const u8 {
        const text = try arena.print("{f}", .{std.json.fmt(input, .{})});
        const raw = try self.open();
        defer self.view.release();
        var out: core.Buffer = .{};
        const status = c.zembed_runtime_fs(raw, core.str(action), core.str(text), &out.raw);
        try core.check(Admission, error.Storage, status);
        return out.take(arena);
    }

    // Runs one call whose reply holds nothing.
    fn change(self: *const Files, action: []const u8, input: anytype) Admission!void {
        var arena: std.heap.ArenaAllocator = .init(self.view.shared.gpa);
        defer arena.deinit();
        _ = try self.call(arena.allocator(), action, input);
    }

    // Runs one call that replies with a path, which the owner keeps.
    fn named(self: *const Files, action: []const u8, input: Path) Admission![]const u8 {
        var arena: std.heap.ArenaAllocator = .init(self.view.shared.gpa);
        defer arena.deinit();
        const text = try self.call(arena.allocator(), action, input);
        return self.view.shared.path(try json.parse([]const u8, arena.allocator(), text));
    }

    /// The edits to the read-only backend at `mount`, which the runtime keeps in its private
    /// tree. The arena owns the result. A path that names no read-only mount fails with
    /// `NotFound`, and a view without a read grant on it with `Denied`.
    pub fn changes(self: *const Files, arena: Allocator, mount: []const u8) Admission!Changes {
        const wire = try json.parse(Record, arena, try self.call(arena, "changes", Path{ .path = mount }));
        return wire.changes(arena);
    }

    /// Apply a Hand's edits to the read-only mount at `mount` against the base it started
    /// from, all or none. A path the Hand left as the base showed keeps this runtime's newer
    /// edit. A path both sides changed differently, or a backend revision that differs from
    /// either record's, returns a conflict and changes nothing. A store commits every change
    /// at once. The backend never changes. A view without a write grant on the mount fails
    /// with `Denied`, and a path that is not absolute and canonical with `InvalidPath`.
    pub fn apply(self: *const Files, arena: Allocator, mount: []const u8, edits: Apply) Admission!Applied {
        const text = try self.call(arena, "apply", .{
            .path = mount,
            .changes = Edits{ .record = &edits.changes },
            .base = Edits{ .record = &edits.base },
        });
        return json.parse(Applied, arena, text);
    }

    // The wire keeps every changed mode in one list, a file's under its path.
    const Edits = struct {
        record: *const Changes,

        pub fn jsonStringify(self: Edits, out: *std.json.Stringify) std.json.Stringify.Error!void {
            const record = self.record;
            try out.beginObject();
            if (record.version) |version| {
                try out.objectField("version");
                try out.write(version);
            }
            try out.objectField("files");
            try out.beginArray();
            for (record.files) |file| {
                try out.beginObject();
                try out.objectField("path");
                try out.write(file.path);
                try out.objectField("data");
                try out.beginWriteRaw();
                try json.base64(out.writer, file.data);
                out.endWriteRaw();
                try out.endObject();
            }
            try out.endArray();
            inline for (.{ "directories", "deleted", "links", "moved" }) |name| {
                try out.objectField(name);
                try out.write(@field(record, name));
            }
            try out.objectField("modes");
            try out.beginArray();
            for (record.files) |file| if (file.mode != 0o644) try out.write(Changes.Mode{ .path = file.path, .mode = file.mode });
            for (record.modes) |entry| try out.write(entry);
            try out.endArray();
            try out.endObject();
        }
    };

    const Record = struct {
        version: ?[]const u8 = null,
        files: []const struct { path: []const u8, data: []const u8 } = &.{},
        directories: []const []const u8 = &.{},
        deleted: []const []const u8 = &.{},
        links: []const Changes.Link = &.{},
        modes: []const Changes.Mode = &.{},
        moved: []const Changes.Move = &.{},

        // Both lists arrive in path order, so one pass moves each file's mode to its file.
        fn changes(record: Record, arena: Allocator) Admission!Changes {
            const decoder = std.base64.standard.Decoder;
            const files = try arena.alloc(Changes.File, record.files.len);
            const modes = try arena.alloc(Changes.Mode, record.modes.len);
            var kept: usize = 0;
            var at: usize = 0;
            for (record.files, files) |from, *file| {
                const size = decoder.calcSizeForSlice(from.data) catch return error.Unsupported;
                const data = try arena.alloc(u8, size);
                decoder.decode(data, from.data) catch return error.Unsupported;
                file.* = .{ .path = from.path, .data = data };
                while (at < record.modes.len) : (at += 1) {
                    const entry = record.modes[at];
                    switch (std.mem.order(u8, entry.path, from.path)) {
                        .lt => {
                            modes[kept] = entry;
                            kept += 1;
                        },
                        .eq => file.mode = entry.mode,
                        .gt => break,
                    }
                }
            }
            for (record.modes[at..]) |entry| {
                modes[kept] = entry;
                kept += 1;
            }
            return .{
                .version = record.version,
                .files = files,
                .directories = record.directories,
                .deleted = record.deleted,
                .links = record.links,
                .modes = modes[0..kept],
                .moved = record.moved,
            };
        }
    };

    /// Prepares each read-only mount, so a repository pins its commit, loads its file list and
    /// loads its preloaded files. A mount whose host answers later fails with `Pending`, and a
    /// retry once the answers land continues where it stopped.
    pub fn prepare(self: *const Files) Admission!void {
        return self.change("prepare", .{});
    }

    /// Claims the live mount at `mount` for this view, which fences every earlier session of
    /// it. A path that names no live mount fails with `NotFound`, and a view without a read
    /// grant on it or the fs tool with `Denied`. A worker that answers later fails with
    /// `Pending`, and a retry once the answer lands continues where it stopped.
    pub fn claim(self: *const Files, mount: []const u8) live.Error!LiveSession {
        const raw = self.view.acquire() catch return error.Closed;
        defer self.view.release();
        try self.view.shared.reload();
        var out: ?*c.zembed_live = null;
        try core.check(live.Error, error.Unavailable, c.zembed_live_claim(raw, core.str(mount), &out));
        return .{ .shared = self.view.shared, .raw = out.? };
    }

    /// One claim of a live mount, which the caller ends with `deinit`. A later claim of the
    /// same mount fences it, and closing or revoking its view refuses every later effect.
    pub const LiveSession = struct {
        shared: *host.Shared,
        raw: *c.zembed_live,

        pub fn deinit(self: *LiveSession) void {
            c.zembed_live_release(self.raw);
            self.* = undefined;
        }

        /// Runs one effect. The reply's bytes live in `arena`. A request whose ID the worker
        /// saved returns the saved reply, even after the file changed.
        pub fn execute(self: LiveSession, arena: Allocator, request: live.Request) live.Error!live.Reply {
            return (try self.bulk(arena, &.{request}))[0];
        }

        /// Runs each effect in order and stops at the first failure. After an interruption,
        /// run the same list with the same IDs: the saved prefix replays. A worker that
        /// answers later fails the call with `Pending`, and the same call retried once the
        /// answers land replays the answers it already has.
        pub fn bulk(self: LiveSession, arena: Allocator, requests: []const live.Request) live.Error![]live.Reply {
            try self.shared.reload();
            var text: std.Io.Writer.Allocating = .init(self.shared.gpa);
            defer text.deinit();
            live.pack(&text.writer, requests) catch |err| return switch (err) {
                error.WriteFailed => error.OutOfMemory,
                error.Invalid, error.Limit => |other| other,
            };
            var out: core.Buffer = .{};
            const status = c.zembed_live_execute(self.raw, core.str(text.written()), &out.raw);
            try core.check(live.Error, error.Unavailable, status);
            return live.unpack(arena, try out.take(arena), requests.len);
        }
    };

    /// Read at most buffer.len bytes. A range past EOF returns an empty slice.
    pub fn readFile(self: *const Files, options: Read) Admission![]const u8 {
        const raw = try self.open();
        defer self.view.release();
        var window: Window = .{ .buffer = options.buffer };
        const length: u32 = @min(options.buffer.len, std.math.maxInt(u32) - 1);
        var out: c.zembed_str = undefined;
        const status = c.zembed_runtime_fs_read(raw, core.str(options.path), options.offset, length, &window.reserve(), &out);
        try window.check(status);
        return options.buffer[0..out.len];
    }

    /// Refuse the entire window if the caller's buffer is too small.
    pub fn readText(self: *const Files, options: Lines) Admission!Text {
        const Wire = struct { file: Observation, lineCount: u32, startLine: u32, text: []const u8, truncated: bool };
        var arena: std.heap.ArenaAllocator = .init(self.view.shared.gpa);
        defer arena.deinit();
        const reply = try self.call(arena.allocator(), "readText", .{
            .path = options.path,
            .startLine = options.start_line,
            .lineCount = options.line_count,
        });
        const wire = try json.parse(Wire, arena.allocator(), reply);
        if (wire.text.len > options.buffer.len) return error.Limit;
        const text = options.buffer[0..wire.text.len];
        @memcpy(text, wire.text);
        return .{
            .file = .{
                .path = try self.view.shared.path(wire.file.path),
                .version = try parseVersion(wire.file.version),
                .start_byte = wire.file.startByte,
                .end_byte = wire.file.endByte,
                .whole = wire.file.whole,
            },
            .text = text,
            .start_line = wire.startLine,
            .line_count = wire.lineCount,
            .truncated = wire.truncated,
        };
    }

    // A file's observation on the wire, whose version is `machine:revision`.
    const Observation = struct {
        path: []const u8,
        version: []const u8,
        startByte: u32,
        endByte: u32,
        whole: bool,

        fn of(buffer: *[43]u8, file: File) Observation {
            return .{
                .path = file.path,
                .version = std.fmt.bufPrint(buffer, "{x}:{d}", .{ &file.version.machine, file.version.revision }) catch unreachable,
                .startByte = file.start_byte,
                .endByte = file.end_byte,
                .whole = file.whole,
            };
        }
    };

    fn parseVersion(text: []const u8) error{Unsupported}!Version {
        var version: Version = undefined;
        const machine, const revision = std.mem.cutScalar(u8, text, ':') orelse return error.Unsupported;
        if (machine.len != 32) return error.Unsupported;
        _ = std.fmt.hexToBytes(&version.machine, machine) catch return error.Unsupported;
        version.revision = std.fmt.parseUnsigned(u32, revision, 10) catch return error.Unsupported;
        return version;
    }

    pub fn appendFile(self: *const Files, options: zembed.Runtime.Seed) Admission!Commit {
        return self.store(3, options.path, options.data);
    }

    pub fn writeFile(self: *const Files, options: Write) Admission!Commit {
        const mode: u32 = switch (options.mode) {
            .upsert => 0,
            .create => 1,
            .replace => 2,
        };
        return self.store(mode, options.path, options.data);
    }

    fn store(self: *const Files, mode: u32, path: []const u8, data: []const u8) Admission!Commit {
        const raw = try self.open();
        defer self.view.release();
        var out: c.zembed_commit = undefined;
        const status = c.zembed_runtime_fs_write(raw, mode, core.str(path), core.str(data), &out);
        try core.check(Admission, error.Storage, status);
        if (out.status != 0) return .conflict;
        return .{ .committed = .{
            .paths = .{try self.view.shared.path(out.path[0..out.path_len])},
            .version = .{ .machine = out.incarnation, .revision = out.revision },
        } };
    }

    // Runs a text write and reads its commit.
    fn commit(self: *const Files, arena: Allocator, action: []const u8, input: anytype) Admission!Commit {
        const Wire = struct {
            status: enum { committed, conflict, @"no-match", ambiguous },
            paths: []const []const u8 = &.{},
            version: []const u8 = "",
        };
        const wire = try json.parse(Wire, arena, try self.call(arena, action, input));
        return switch (wire.status) {
            .committed => .{ .committed = .{
                .paths = .{if (wire.paths.len == 1) try self.view.shared.path(wire.paths[0]) else return error.Unsupported},
                .version = try parseVersion(wire.version),
            } },
            .conflict => .conflict,
            .@"no-match" => .no_match,
            .ambiguous => .ambiguous,
        };
    }

    pub fn writeText(self: *const Files, options: WriteText) Admission!Commit {
        var arena: std.heap.ArenaAllocator = .init(self.view.shared.gpa);
        defer arena.deinit();
        var version: [43]u8 = undefined;
        return switch (options.target) {
            .path => |path| self.commit(arena.allocator(), "writeText", .{ .path = path, .text = options.text }),
            .file => |file| self.commit(arena.allocator(), "writeText", .{
                .file = Observation.of(&version, file),
                .text = options.text,
            }),
        };
    }

    pub fn edit(self: *const Files, options: Edit) Admission!Commit {
        var arena: std.heap.ArenaAllocator = .init(self.view.shared.gpa);
        defer arena.deinit();
        var version: [43]u8 = undefined;
        return self.commit(arena.allocator(), "edit", .{
            .file = Observation.of(&version, options.file),
            .oldText = options.old_text,
            .newText = options.new_text,
            .replaceAll = options.replace_all,
            .request = options.request,
        });
    }

    /// Follow every symbolic link in the path.
    pub fn stat(self: *const Files, options: Path) Admission!Stat {
        return self.describe(options.path, 1);
    }

    /// Describe a final symbolic link itself.
    pub fn lstat(self: *const Files, options: Path) Admission!Stat {
        return self.describe(options.path, 0);
    }

    fn describe(self: *const Files, path: []const u8, follow: u32) Admission!Stat {
        const raw = try self.open();
        defer self.view.release();
        var out: c.zembed_stat = undefined;
        const status = c.zembed_runtime_fs_stat(raw, core.str(path), follow, &out);
        try core.check(Admission, error.Storage, status);
        return .{
            .size = out.size,
            .type = std.enums.fromInt(@FieldType(Stat, "type"), out.type) orelse return error.Unsupported,
            .mode = out.mode,
            .nlink = out.nlink,
            .uid = out.uid,
            .gid = out.gid,
            .atime_ms = out.atime_ms,
            .mtime_ms = out.mtime_ms,
            .ctime_ms = out.ctime_ms,
            .birthtime_ms = out.birthtime_ms,
        };
    }

    /// Replace the permission bits and keep the type bits.
    pub fn chmod(self: *const Files, options: Chmod) Admission!void {
        return self.change("chmod", options);
    }

    /// Store the owner and group. The volume enforces no ownership.
    pub fn chown(self: *const Files, options: Chown) Admission!void {
        return self.change("chown", options);
    }

    /// A time that is not finite fails with `InvalidRange`.
    pub fn utimes(self: *const Files, options: Utimes) Admission!void {
        return self.touch("utimes", options);
    }

    /// Node's `lutimes`: a final symbolic link takes the times itself.
    pub fn lutimes(self: *const Files, options: Utimes) Admission!void {
        return self.touch("lutimes", options);
    }

    fn touch(self: *const Files, action: []const u8, options: Utimes) Admission!void {
        if (!std.math.isFinite(options.atime_ms) or !std.math.isFinite(options.mtime_ms)) return error.InvalidRange;
        // Node's numeric times count seconds.
        return self.change(action, .{
            .path = options.path,
            .atime = options.atime_ms / std.time.ms_per_s,
            .mtime = options.mtime_ms / std.time.ms_per_s,
        });
    }

    /// Resolution checks the grants of the target, never those of the link.
    pub fn symlink(self: *const Files, options: Symlink) Admission!void {
        return self.change("symlink", options);
    }

    /// Copy the link's target into the caller's buffer.
    pub fn readlink(self: *const Files, options: Readlink) Admission![]const u8 {
        var arena: std.heap.ArenaAllocator = .init(self.view.shared.gpa);
        defer arena.deinit();
        const reply = try self.call(arena.allocator(), "readlink", Path{ .path = options.path });
        const target = try json.parse([]const u8, arena.allocator(), reply);
        if (target.len > options.buffer.len) return error.Limit;
        @memcpy(options.buffer[0..target.len], target);
        return options.buffer[0..target.len];
    }

    /// Both names share the file's bytes and metadata.
    pub fn link(self: *const Files, options: HardLink) Admission!void {
        return self.change("link", options);
    }

    pub fn access(self: *const Files, options: Path) Admission!void {
        _ = try self.stat(options);
    }

    /// The runtime owns the absolute name until teardown.
    pub fn realpath(self: *const Files, options: Path) Admission![]const u8 {
        return self.named("realpath", options);
    }

    /// The runtime owns the absolute name until teardown. Pass the prefix in path.
    pub fn mkdtemp(self: *const Files, options: Path) Admission![]const u8 {
        return self.named("mkdtemp", options);
    }

    /// Return sorted child names in the caller's buffer.
    pub fn readdir(self: *const Files, options: List) Admission!NamesIterator {
        const raw = try self.open();
        defer self.view.release();
        var window: Window = .{ .buffer = options.buffer };
        var out: c.zembed_str = undefined;
        try window.check(c.zembed_runtime_fs_readdir(raw, core.str(options.path), &window.reserve(), &out));
        return std.mem.tokenizeScalar(u8, options.buffer[0..out.len], 0);
    }

    pub const Dirent = struct { name: []const u8, type: @FieldType(Stat, "type") };
    pub const Dirents = struct {
        files: Files,
        path: []const u8,
        names: NamesIterator,

        /// The caller's buffer owns each name. A concurrent removal can fail stat.
        pub fn next(self: *Dirents) Admission!?Dirent {
            const name = self.names.next() orelse return null;
            var buf: [c.ZEMBED_MAX_PATH]u8 = undefined;
            const child = if (std.mem.eql(u8, self.path, ".")) name else std.fmt.bufPrint(
                &buf,
                "{s}/{s}",
                .{ self.path, name },
            ) catch return error.Limit;
            const info = try self.files.lstat(.{ .path = child });
            return .{ .name = name, .type = info.type };
        }
    };

    /// The iterator borrows the path and buffer. Each step checks the view's grant.
    pub fn readdirWithFileTypes(self: *const Files, options: List) Admission!Dirents {
        return .{ .files = self.*, .path = options.path, .names = try self.readdir(options) };
    }

    /// Pass the pattern in path. The iterator borrows the caller's buffer.
    pub fn glob(self: *const Files, options: List) Admission!NamesIterator {
        var arena: std.heap.ArenaAllocator = .init(self.view.shared.gpa);
        defer arena.deinit();
        const reply = try self.call(arena.allocator(), "glob", Path{ .path = options.path });
        var out: std.Io.Writer = .fixed(options.buffer);
        for (try json.parse([]const []const u8, arena.allocator(), reply), 0..) |name, i| {
            if (i != 0) out.writeByte(0) catch return error.Limit;
            out.writeAll(name) catch return error.Limit;
        }
        return std.mem.tokenizeScalar(u8, out.buffered(), 0);
    }

    pub fn mkdir(self: *const Files, options: Directory) Admission!void {
        return self.change("mkdir", options);
    }

    pub fn rename(self: *const Files, options: Rename) Admission!void {
        return self.change("rename", options);
    }

    pub fn rm(self: *const Files, options: Remove) Admission!void {
        return self.change("rm", options);
    }

    pub fn unlink(self: *const Files, options: Path) Admission!void {
        return self.change("unlink", options);
    }

    pub fn rmdir(self: *const Files, options: Directory) Admission!void {
        return self.change("rmdir", options);
    }

    pub fn copyFile(self: *const Files, options: CopyFile) Admission!void {
        return self.change("copyFile", options);
    }

    pub fn cp(self: *const Files, options: Copy) Admission!void {
        return self.change("cp", options);
    }

    pub fn truncate(self: *const Files, options: Truncate) Admission!void {
        return self.change("truncate", options);
    }
};
