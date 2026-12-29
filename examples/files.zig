//! Run the private volume transcript without an interpreter.
const std = @import("std");
const sdk = @import("sdk");
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const equal = std.testing.expectEqualStrings;

pub fn main(init: std.process.Init) !void {
    try transcript(init, .{});
    // The same transcript runs on host storage, which then holds every committed byte.
    var memory: Memory = .{ .gpa = init.gpa };
    defer memory.deinit();
    try transcript(init, .{ .backend = memory.backend() });
    try equal("A\nX", memory.files.get("/lines").?.?);
    try expect(memory.files.get("/work") == null);
    try checkRoot(init);
    try checkMounts(init);
    try checkOverlay(init);
    try checkOpaque(init);
    try checkGitHub(init);
    try checkReserved(init);
    try checkReplacement(init);
    try checkMetadata(init);
    try std.Io.File.stdout().writeStreamingAll(init.io, "A -> AB -> XB -> A, lines: A / X\n");
}

// A backend can appear at the host's own path, so the guest and the host share names.
fn checkRoot(init: std.process.Init) !void {
    var memory: Memory = .{ .gpa = init.gpa };
    defer memory.deinit();
    const moved: sdk.Runtime.Filesystem = .{ .backend = memory.backend(), .root = "/project" };
    var box = try sdk.Runtime.createLite(init.gpa, init.io, .{
        .files = &.{.{ .path = "/project/seed", .data = "21" }},
        .tools = &.{ sdk.javascript(.{}), sdk.fs(moved) },
    });
    defer box.deinit();
    try equal("/project", box.capabilities.cwd.?);
    var result = try box.js.exec(
        \\const seed = await tools.fs.readFile('/project/seed', 'utf8')
        \\await tools.fs.writeFile('out', String(2 * Number(seed)))
        \\text(await tools.fs.realpath('out'))
    , .{});
    defer result.deinit();
    try equal("/project/out", result.output[0].text);
    try equal("42", memory.files.get("/out").?.?);
    var buf: [8]u8 = undefined;
    try equal("42", try box.fs.readFile(.{ .path = "/project/out", .buffer = &buf }));
    try expectError(error.Denied, box.fs.readFile(.{ .path = "/work/out", .buffer = &buf }));
    const private: sdk.Runtime.Filesystem = .{ .root = "/project" };
    try expectError(error.Unsupported, sdk.Runtime.createLite(init.gpa, init.io, .{
        .tools = &.{sdk.fs(private)},
    }));
}

// Two repositories mount beside the private tree. A move between them changes neither.
fn checkMounts(init: std.process.Init) !void {
    var app: Memory = .{ .gpa = init.gpa };
    defer app.deinit();
    var docs: Memory = .{ .gpa = init.gpa };
    defer docs.deinit();
    var box = try sdk.Runtime.createLite(init.gpa, init.io, .{
        .tools = &.{sdk.fs(.{ .mounts = &.{
            .{ .path = "/repos/app", .backend = app.backend() },
            .{ .path = "/repos/docs", .backend = docs.backend() },
        } })},
        .cwd = "/repos/app",
    });
    defer box.deinit();
    _ = try box.fs.writeFile(.{ .path = "notes.md", .data = "ship it" });
    const move: sdk.Runtime.Files.Rename = .{ .path = "notes.md", .dest = "/repos/docs/notes.md" };
    try expectError(error.CrossDevice, box.fs.rename(move));
    try box.fs.copyFile(.{ .path = "notes.md", .dest = "/repos/docs/notes.md" });
    try expectError(error.Busy, box.fs.rm(.{ .path = "/repos/docs", .recursive = true }));
    try equal("ship it", docs.files.get("/notes.md").?.?);
}

// A backend without change calls stays read-only, and the runtime keeps the edits.
fn checkOverlay(init: std.process.Init) !void {
    var repo: Memory = .{ .gpa = init.gpa };
    defer repo.deinit();
    const seed = repo.backend();
    try seed.mkdir.?(&repo, "/docs");
    for ([_][2][]const u8{
        .{ "/docs/guide.md", "G" }, .{ "/old.ts", "O" }, .{ "/a.ts", "A" },
    }) |file| try seed.write.?(&repo, file[0], file[1]);
    var lower = repo.backend();
    lower.write = null;
    lower.mkdir = null;
    lower.remove = null;
    lower.rename = null;
    var box = try sdk.Runtime.createLite(init.gpa, init.io, .{
        .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = lower }} })},
        .cwd = "/repo",
    });
    defer box.deinit();
    _ = try box.fs.writeFile(.{ .path = "a.ts", .data = "B" });
    try box.fs.rm(.{ .path = "old.ts" });
    try box.fs.mkdir(.{ .path = "new" });
    try box.fs.rename(.{ .path = "docs/guide.md", .dest = "new/guide.md" });
    // A directory the backend holds moves by redirect, so none of its files load.
    try box.fs.rename(.{ .path = "docs", .dest = "manual" });
    try equal("A", repo.files.get("/a.ts").?.?);
    try equal("G", repo.files.get("/docs/guide.md").?.?);
    var buf: [64]u8 = undefined;
    try equal("B", try box.fs.readFile(.{ .path = "a.ts", .buffer = &buf }));
    var names = try box.fs.readdir(.{ .path = ".", .buffer = &buf });
    for ([_][]const u8{ "a.ts", "manual", "new" }) |name| try equal(name, names.next().?);
    try expect(names.next() == null);
    try expectError(error.NotFound, box.fs.readFile(.{ .path = "old.ts", .buffer = &buf }));
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    const edits = try box.fs.changes(arena.allocator(), "/repo");
    try expect(edits.files.len == 2);
    try equal("/a.ts", edits.files[0].path);
    try equal("B", edits.files[0].data);
    try equal("/new/guide.md", edits.files[1].path);
    try expect(edits.directories.len == 1);
    try equal("/new", edits.directories[0]);
    try expect(edits.deleted.len == 3);
    try equal("/docs", edits.deleted[0]);
    try equal("/manual/guide.md", edits.deleted[1]);
    try equal("/old.ts", edits.deleted[2]);
    try expect(edits.moved.len == 1);
    try equal("/docs", edits.moved[0].from);
    try equal("/manual", edits.moved[0].to);
    try expectError(error.NotFound, box.fs.changes(arena.allocator(), "/work"));
    // Another runtime over the same backend reaches the same view by applying the edits.
    var copy = try sdk.Runtime.createLite(init.gpa, init.io, .{
        .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = lower }} })},
        .cwd = "/repo",
    });
    defer copy.deinit();
    // The base is the record the edits started from: here the copy's own empty one.
    const base = try copy.fs.changes(arena.allocator(), "/repo");
    const applied = try copy.fs.apply(arena.allocator(), "/repo", .{ .changes = edits, .base = base });
    try expect(applied.status == .committed);
    var again = try copy.fs.readdir(.{ .path = "manual", .buffer = &buf });
    try expect(again.next() == null);
    try equal("G", try copy.fs.readFile(.{ .path = "new/guide.md", .buffer = &buf }));
    const reader = try copy.scope(.{ .permissions = .{ .read = &.{"/repo"}, .write = &.{} } });
    try expectError(error.Denied, reader.fs.apply(arena.allocator(), "/repo", .{ .changes = edits, .base = base }));
    try checkStoredOverlay(init, lower);
}

// A directory made where the backend held nothing hides what the backend gains below it, so
// files written there never ask the backend (M9 of specs/core/008-mounts).
fn checkOpaque(init: std.process.Init) !void {
    var repo: Memory = .{ .gpa = init.gpa };
    defer repo.deinit();
    var lower = repo.backend();
    lower.write = null;
    lower.mkdir = null;
    lower.remove = null;
    lower.rename = null;
    var box = try sdk.Runtime.createLite(init.gpa, init.io, .{
        .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = lower }} })},
        .cwd = "/repo",
    });
    defer box.deinit();
    try box.fs.mkdir(.{ .path = "out" });
    const seed = repo.backend();
    try seed.mkdir.?(&repo, "/out");
    try seed.write.?(&repo, "/out/late.ts", "L");
    const asks = repo.asks;
    try box.fs.mkdir(.{ .path = "out/deep" });
    _ = try box.fs.writeFile(.{ .path = "out/deep/a.ts", .data = "A" });
    var buf: [64]u8 = undefined;
    try expectError(error.NotFound, box.fs.readFile(.{ .path = "out/late.ts", .buffer = &buf }));
    var names = try box.fs.readdir(.{ .path = "out", .buffer = &buf });
    try equal("deep", names.next().?);
    try expect(names.next() == null);
    try expect(repo.asks == asks);
}

// A store keeps a read-only mount's edits, so a restore finds them again.
fn checkStoredOverlay(init: std.process.Init, lower: sdk.Runtime.Filesystem.Backend) !void {
    var store = try sdk.stores.memory(init.gpa, init.io);
    defer store.deinit();
    const tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = lower }} })};
    {
        const create: sdk.Runtime.Create = .{ .store = &store, .tools = tools };
        var box = try sdk.Runtime.createLite(init.gpa, init.io, create);
        defer box.deinit();
        _ = try box.fs.writeFile(.{ .path = "/repo/a.ts", .data = "kept" });
        try box.fs.rm(.{ .path = "/repo/old.ts" });
        try box.fs.rename(.{ .path = "/repo/docs", .dest = "/repo/manual" });
    }
    var box = try sdk.Runtime.restoreLite(init.gpa, init.io, .{ .store = &store, .tools = tools });
    defer box.deinit();
    var buf: [16]u8 = undefined;
    try equal("kept", try box.fs.readFile(.{ .path = "/repo/a.ts", .buffer = &buf }));
    try expectError(error.NotFound, box.fs.readFile(.{ .path = "/repo/old.ts", .buffer = &buf }));
    try equal("G", try box.fs.readFile(.{ .path = "/repo/manual/guide.md", .buffer = &buf }));
    // A writable mount keeps no receipts, so a store still refuses it.
    var repo: Memory = .{ .gpa = init.gpa };
    defer repo.deinit();
    try expectError(error.Unsupported, sdk.Runtime.createLite(init.gpa, init.io, .{
        .store = &store,
        .id = "writable",
        .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = repo.backend() }} })},
    }));
}

fn transcript(init: std.process.Init, filesystem: sdk.Runtime.Filesystem) !void {
    var box = try sdk.Runtime.createLite(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/log", .data = "A" }},
        .tools = &.{sdk.fs(filesystem)},
    });
    defer box.deinit();
    const reader = try box.scope(.{ .permissions = .{ .read = &.{"/work"} } });
    var buf: [64]u8 = undefined;
    const log: sdk.Runtime.Files.Lines = .{ .path = "log", .buffer = &buf };
    try expect(box.capabilities.languages.len == 0);
    try expectError(error.CapabilityDenied, box.js.session.create(.{}));
    const first = try (try reader.scope(.{})).fs.readText(log);
    try equal("A", first.text);
    var edit: sdk.Runtime.Files.Edit = .{ .file = first.file, .old_text = "A", .new_text = "X" };
    try expectError(error.Denied, reader.fs.edit(edit));
    try expectError(error.Denied, reader.fs.appendFile(.{ .path = "log", .data = "B" }));
    const denied = try reader.scope(.{ .permissions = .{ .read = &.{}, .write = &.{} } });
    try expectError(error.Denied, denied.fs.readText(log));
    try expectError(error.Denied, reader.scope(.{ .permissions = .{ .write = &.{"/work"} } }));
    try expect(std.meta.eql((try reader.fs.readText(log)).file, first.file));
    const peer = try box.scope(.{});
    try expect(try peer.fs.appendFile(.{ .path = "/work/log", .data = "B" }) == .committed);
    try expect(try box.fs.edit(edit) == .conflict);
    const second = try reader.fs.readText(log);
    try equal("AB", second.text);
    edit.file = second.file;
    const fresh = try box.fs.edit(edit);
    try expect(fresh == .committed);
    try equal("XB", try reader.fs.readFile(.{ .path = "log", .buffer = &buf }));
    const current = try reader.fs.readText(log);
    try expect(current.file.whole);
    try expect(std.meta.eql(current.file.version, fresh.committed.version));
    const reset = try box.fs.writeText(.{ .target = .{ .file = current.file }, .text = "A" });
    try expect(reset == .committed);
    edit.file = first.file;
    const reverted = try reader.fs.readText(log);
    try equal("A", reverted.text);
    try expect(std.meta.eql(reverted.file.version, reset.committed.version));
    // A backend version names bytes, so a reference to equal bytes still applies.
    const stale = try box.fs.edit(edit);
    if (filesystem.backend == null) try expect(stale == .conflict) else {
        try expect(stale == .committed);
        const undo = try reader.fs.readText(log);
        try expect(try box.fs.writeText(.{ .target = .{ .file = undo.file }, .text = "A" }) == .committed);
    }
    const create: sdk.Runtime.Files.WriteText = .{ .target = .{ .path = "lines" }, .text = "A\nA" };
    try expect(try box.fs.writeText(create) == .committed);
    try expect(try box.fs.writeText(create) == .conflict);
    const line = try reader.fs.readText(.{
        .path = "lines",
        .start_line = 2,
        .line_count = 1,
        .buffer = &buf,
    });
    try expect(!line.file.whole);
    try expect(!line.truncated);
    edit.file = line.file;
    try expect(try box.fs.edit(edit) == .committed);
    try equal("A\nX", try reader.fs.readFile(.{ .path = "lines", .buffer = &buf }));
    try namespace(box, reader);
    box.close();
    try expectError(error.Closed, reader.fs.readText(log));
}

// Host storage as a flat map. A null value marks a directory. The root is implicit.
const Memory = struct {
    gpa: std.mem.Allocator,
    files: std.StringArrayHashMapUnmanaged(?[]u8) = .empty,
    /// The reads, lists and stats the backend answered.
    asks: u32 = 0,
    const Backend = sdk.Runtime.Filesystem.Backend;
    const Failure = sdk.Runtime.Filesystem.Failure;

    fn deinit(self: *Memory) void {
        for (self.files.keys(), self.files.values()) |key, value| {
            self.gpa.free(key);
            if (value) |data| self.gpa.free(data);
        }
        self.files.deinit(self.gpa);
    }

    fn backend(self: *Memory) Backend {
        return .{
            .context = self,
            .read = read,
            .write = write,
            .list = list,
            .stat = stat,
            .mkdir = mkdir,
            .remove = remove,
            .rename = rename,
        };
    }

    fn from(context: ?*anyopaque) *Memory {
        return @ptrCast(@alignCast(context.?));
    }

    fn parent(self: *Memory, path: []const u8) Failure!void {
        const end = std.mem.findScalarLast(u8, path, '/').?;
        if (end == 0) return;
        const entry = self.files.get(path[0..end]) orelse return error.NotFound;
        if (entry != null) return error.NotDirectory;
    }

    fn children(self: *Memory, path: []const u8) bool {
        for (self.files.keys()) |key| {
            if (key.len > path.len and std.mem.startsWith(u8, key, path) and key[path.len] == '/')
                return true;
        }
        return std.mem.eql(u8, path, "/") and self.files.count() != 0;
    }

    fn read(context: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Failure!void {
        from(context).asks += 1;
        const entry = from(context).files.get(path) orelse return error.NotFound;
        const data = entry orelse return error.IsDirectory;
        out.writeAll(data) catch return error.Storage;
    }

    fn write(context: ?*anyopaque, path: []const u8, data: []const u8) Failure!void {
        const self = from(context);
        try self.parent(path);
        const copy = self.gpa.dupe(u8, data) catch return error.Storage;
        if (self.files.getPtr(path)) |slot| {
            const old = slot.* orelse {
                self.gpa.free(copy);
                return error.IsDirectory;
            };
            self.gpa.free(old);
            slot.* = copy;
            return;
        }
        const key = self.gpa.dupe(u8, path) catch return error.Storage;
        self.files.put(self.gpa, key, copy) catch return error.Storage;
    }

    fn list(context: ?*anyopaque, path: []const u8, entries: *sdk.Runtime.Filesystem.Entries) Failure!void {
        const self = from(context);
        self.asks += 1;
        if (!std.mem.eql(u8, path, "/")) {
            const entry = self.files.get(path) orelse return error.NotFound;
            if (entry != null) return error.NotDirectory;
        }
        const base = if (std.mem.eql(u8, path, "/")) "" else path;
        for (self.files.keys(), self.files.values()) |key, value| {
            if (key.len <= base.len + 1 or !std.mem.startsWith(u8, key, base)) continue;
            if (key[base.len] != '/') continue;
            const name = key[base.len + 1 ..];
            if (std.mem.findScalar(u8, name, '/') != null) continue;
            try entries.add(name, if (value == null) .directory else .file);
        }
    }

    fn stat(context: ?*anyopaque, path: []const u8) Failure!sdk.Runtime.Filesystem.Stat {
        from(context).asks += 1;
        if (std.mem.eql(u8, path, "/")) return .{ .kind = .directory };
        const entry = from(context).files.get(path) orelse return error.NotFound;
        const data = entry orelse return .{ .kind = .directory };
        return .{ .kind = .file, .size = data.len };
    }

    fn mkdir(context: ?*anyopaque, path: []const u8) Failure!void {
        const self = from(context);
        if (self.files.contains(path)) return error.Exists;
        try self.parent(path);
        const key = self.gpa.dupe(u8, path) catch return error.Storage;
        self.files.put(self.gpa, key, null) catch return error.Storage;
    }

    fn remove(context: ?*anyopaque, path: []const u8) Failure!void {
        const self = from(context);
        const entry = self.files.fetchSwapRemove(path) orelse return error.NotFound;
        if (entry.value == null and self.children(path)) {
            self.files.put(self.gpa, entry.key, null) catch return error.Storage;
            return error.NotEmpty;
        }
        self.gpa.free(entry.key);
        if (entry.value) |data| self.gpa.free(data);
    }

    // Move the entry and everything below it, replacing a file or empty directory.
    fn rename(context: ?*anyopaque, source: []const u8, dest: []const u8) Failure!void {
        const self = from(context);
        if (!self.files.contains(source)) return error.NotFound;
        try self.parent(dest);
        if (self.files.contains(dest)) remove(context, dest) catch |err| return err;
        var i: usize = 0;
        while (i < self.files.count()) {
            const key = self.files.keys()[i];
            const inside = std.mem.eql(u8, key, source) or
                (std.mem.startsWith(u8, key, source) and key[source.len] == '/');
            if (!inside) {
                i += 1;
                continue;
            }
            const value = self.files.values()[i];
            const moved = std.mem.concat(self.gpa, u8, &.{ dest, key[source.len..] }) catch
                return error.Storage;
            self.files.swapRemoveAt(i);
            self.gpa.free(key);
            self.files.put(self.gpa, moved, value) catch return error.Storage;
            i = 0;
        }
    }
};

fn namespace(box: sdk.Runtime, reader: sdk.Runtime.View) !void {
    // Move and copy files without leaving the private volume.
    try box.fs.mkdir(.{ .path = "docs/pages", .recursive = true });
    _ = try box.fs.writeFile(.{ .path = "docs/pages/a", .data = "old" });
    _ = try box.fs.writeFile(.{ .path = "docs/pages/a", .data = "new" });
    try box.fs.copyFile(.{ .path = "docs/pages/a", .dest = "docs/b" });
    try expectError(error.Exists, box.fs.copyFile(.{
        .path = "docs/pages/a",
        .dest = "docs/b",
        .exclusive = true,
    }));
    try box.fs.truncate(.{ .path = "docs/b", .length = 4 });
    try box.fs.rename(.{ .path = "docs/b", .dest = "docs/c" });
    try expectError(error.Denied, reader.fs.unlink(.{ .path = "docs/c" }));
    try expectError(error.NotFound, reader.fs.access(.{ .path = "docs/b" }));
    try equal("/work/docs/c", try reader.fs.realpath(.{ .path = "docs/c" }));
    try expect((try reader.fs.stat(.{ .path = "docs/c" })).size == 4);
    var buf: [64]u8 = undefined;
    try equal("new\x00", try reader.fs.readFile(.{ .path = "docs/c", .buffer = &buf }));
    var names = try reader.fs.readdir(.{ .path = "docs", .buffer = &buf });
    try equal("c", names.next().?);
    try equal("pages", names.next().?);
    try expect(names.next() == null);
    try box.fs.cp(.{ .path = "docs", .dest = "copy", .recursive = true });
    try box.fs.rm(.{ .path = "docs", .recursive = true });
    var matches = try reader.fs.glob(.{ .path = "copy/*/a", .buffer = &buf });
    try equal("copy/pages/a", matches.next().?);
    try expect(matches.next() == null);
    try expectError(error.IsDirectory, box.fs.unlink(.{ .path = "copy" }));
    try expectError(error.NotEmpty, box.fs.rmdir(.{ .path = "copy" }));
    try box.fs.unlink(.{ .path = "copy/c" });
    try box.fs.rm(.{ .path = "copy/c", .force = true });
    const temp = try box.fs.mkdtemp(.{ .path = "cache-" });
    try expect(std.mem.startsWith(u8, temp, "/work/cache-"));
    try expect((try reader.fs.stat(.{ .path = temp })).type == .directory);
    try box.fs.rmdir(.{ .path = temp });
}

// The volume keeps modes, times and links, as `ls -l` and `test -x` read them.
fn checkMetadata(init: std.process.Init) !void {
    var box = try sdk.Runtime.createLite(init.gpa, init.io, .{
        .files = &.{.{ .path = "/work/price.txt", .data = "21" }},
        .tools = &.{sdk.fs(.{})},
    });
    defer box.deinit();
    try box.fs.chmod(.{ .path = "price.txt", .mode = 0o600 });
    try box.fs.utimes(.{ .path = "price.txt", .atime_ms = 0, .mtime_ms = 1000 });
    try box.fs.symlink(.{ .target = "price.txt", .path = "latest" });
    try box.fs.link(.{ .path = "price.txt", .dest = "copy.txt" });
    const stat = try box.fs.stat(.{ .path = "latest" });
    try expect(stat.mode == 0o100600);
    try expect(stat.mtime_ms == 1000);
    try expect(stat.nlink == 2);
    try expect((try box.fs.lstat(.{ .path = "latest" })).type == .symlink);
    var buf: [16]u8 = undefined;
    try equal("price.txt", try box.fs.readlink(.{ .path = "latest", .buffer = &buf }));
}

// Refuse every new allocation after seeding. A crossing range must go straight into
// the caller's buffer. A failed large splice must leave the observation usable.
fn checkReserved(init: std.process.Init) !void {
    var allocator = std.testing.FailingAllocator.init(init.gpa, .{});
    var box = try sdk.Runtime.createLite(allocator.allocator(), init.io, .{
        .tools = &.{sdk.fs(.{})},
    });
    defer box.deinit();
    var data: [8195]u8 = @splat('x');
    @memcpy(data[4094..4098], "1234");
    @memcpy(data[8192..], "\nA\n");
    try expect(try box.fs.writeFile(.{
        .mode = .create,
        .path = "a",
        .data = &data,
    }) == .committed);
    @memcpy(data[8190..], "\n\xf0\x9f\x90\x88");
    try expect(try box.fs.writeFile(.{
        .mode = .create,
        .path = "b",
        .data = data[0..8193],
    }) == .committed);
    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;
    var buf: [4]u8 = undefined;
    const tail: sdk.Runtime.Files.Lines = .{ .path = "b", .start_line = 2, .buffer = &buf };
    try expectError(error.InvalidText, box.fs.readText(tail));
    for (data[8193..]) |byte| {
        try expect(try box.fs.appendFile(.{ .path = "b", .data = &.{byte} }) == .committed);
    }
    try equal(data[8191..], (try box.fs.readText(tail)).text);
    const range: sdk.Runtime.Files.Read = .{ .path = "a", .offset = 4094, .buffer = &buf };
    try equal("1234", try box.fs.readFile(range));
    try expectError(error.Limit, box.fs.readText(.{ .path = "a", .buffer = &buf }));
    const line = try box.fs.readText(.{ .path = "a", .start_line = 2, .buffer = &buf });
    try equal("A\n", line.text);
    try expect(!allocator.has_induced_failure);
    var edit: sdk.Runtime.Files.Edit = .{ .file = line.file, .old_text = "A", .new_text = &data };
    try expectError(error.OutOfMemory, box.fs.edit(edit));
    try expect(allocator.has_induced_failure);
    edit.new_text = "B";
    try expect(try box.fs.edit(edit) == .committed);
    try expect(try box.fs.appendFile(.{ .path = "a", .data = "C" }) == .committed);
    try equal("B\nC", try box.fs.readFile(.{ .path = "a", .offset = 8193, .buffer = &buf }));
    try equal("1234", try box.fs.readFile(range));

    // Three private pages already fit this replacement. Its last scalar spans two pages.
    try expect(try box.fs.writeFile(.{
        .mode = .replace,
        .path = "a",
        .data = &data,
    }) == .committed);
    const last = try box.fs.readText(.{ .path = "a", .start_line = 2, .buffer = &buf });
    try equal("🐈", last.text);
    try expect(last.file.start_byte == 8191);
    try expect(try box.fs.writeFile(.{
        .mode = .replace,
        .path = "a",
        .data = "X\n",
    }) == .committed);
    try equal("X\n", (try box.fs.readText(.{ .path = "a", .buffer = &buf })).text);
    try equal(data[8191..], (try box.fs.readText(tail)).text);
}

// Exhaust a slab mid-growth, then reuse the original version without another allocation.
fn checkReplacement(init: std.process.Init) !void {
    const boundary = 2 << 20;
    const size = boundary + 3;
    const input = try init.gpa.alloc(u8, size + (192 << 10));
    defer init.gpa.free(input);
    const buf = try init.gpa.alloc(u8, size);
    defer init.gpa.free(buf);
    @memset(input, 'x');
    @memcpy(input[boundary - 2 .. size], "\n🐈");
    var allocator = std.testing.FailingAllocator.init(init.gpa, .{});
    var box = try sdk.Runtime.createLite(allocator.allocator(), init.io, .{
        .tools = &.{sdk.fs(.{})},
        .files = &.{.{ .path = "/work/a", .data = input[0..size] }},
    });
    defer box.deinit();
    const original = try box.fs.readText(.{ .path = "a", .buffer = buf });
    try expect(std.mem.eql(u8, original.text, input[0..size]));
    allocator.fail_index = allocator.alloc_index;
    allocator.resize_fail_index = allocator.resize_index;
    input[0] = 'y';
    try expectError(error.OutOfMemory, box.fs.writeFile(.{
        .mode = .replace,
        .path = "a",
        .data = input,
    }));
    try equal("x", try box.fs.readFile(.{ .path = "a", .buffer = buf[0..1] }));
    input[63] = 0xff;
    const change: sdk.Runtime.Files.WriteText = .{
        .target = .{ .file = original.file },
        .text = input[0..size],
    };
    try expectError(error.InvalidText, box.fs.writeText(change));
    @memcpy(input[63..66], "文");
    try expect(try box.fs.writeText(change) == .committed);
    try equal(input[0..size], try box.fs.readFile(.{ .path = "a", .buffer = buf }));
    const last = try box.fs.readText(.{ .path = "a", .start_line = 2, .buffer = buf[0..4] });
    try equal("🐈", last.text);
    try expect(last.file.start_byte == boundary - 1);
}

const github_commit = "0123456789abcdef0123456789abcdef01234567";

// A GitHub mount pins its tree and preloads at create. A harness can route its requests, as
// this fetcher does with a one-file repository whose blob SHA is from `git hash-object`.
fn checkGitHub(init: std.process.Init) !void {
    var repo = try sdk.github.GitHub.init(init.gpa, .{
        .owner = "wevm",
        .repo = "demo",
        .ref = github_commit,
        .preload = &.{"*.md"},
        .history = 1,
    }, .{ .get = githubGet });
    defer repo.deinit();
    var box = try sdk.Runtime.createLite(init.gpa, init.io, .{
        .tools = &.{
            sdk.fs(.{ .mounts = &.{.{ .path = "/repo", .backend = repo.backend() }} }),
            sdk.sh(),
        },
    });
    defer box.deinit();
    var buf: [16]u8 = undefined;
    try equal("hi\n", try box.fs.readFile(.{ .path = "/repo/README.md", .buffer = &buf }));
    _ = try box.fs.writeFile(.{ .path = "/repo/README.md", .data = "edited" });
    var arena: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena.deinit();
    const changes = try box.fs.changes(arena.allocator(), "/repo");
    try equal(github_commit, changes.version.?);
    // With `history`, git reads the repository's commits and compares the edit with them.
    var git = try box.sh.exec("cd /repo && git log --format=%s && git status --short");
    defer git.deinit();
    try equal("Start\n M README.md\n", git.stdout);
}

fn githubGet(
    _: ?*anyopaque,
    url: []const u8,
    _: []const u8,
    out: *std.Io.Writer,
) sdk.Runtime.Filesystem.Failure!u16 {
    const tree =
        \\{"truncated":false,"tree":[{"path":"README.md","type":"blob",
        \\"sha":"45b983be36b73c0788dc9cbcb76cbb80fc7bb057","size":3}]}
    ;
    const commits =
        \\[{"sha":"0123456789abcdef0123456789abcdef01234567","parents":[],"commit":{
        \\"author":{"name":"Ann","email":"ann@example.com","date":"2023-11-14T22:13:20Z"},
        \\"committer":{"name":"Ann","email":"ann@example.com","date":"2023-11-14T22:13:20Z"},
        \\"message":"Start","tree":{"sha":"444a8fa98e219b9ee8585973bba9425676aba452"}}}]
    ;
    const body = if (std.mem.endsWith(u8, url, "?recursive=1"))
        tree
    else if (std.mem.find(u8, url, "/commits?") != null)
        commits
    else if (std.mem.endsWith(u8, url, "/README.md"))
        "hi\n"
    else
        return 404;
    out.writeAll(body) catch return error.Storage;
    return 200;
}
