//! Drive `guest_files.zig` through the public `sdk` module: every guest `sandbox.fs` action,
//! the Node `fs` workspace protocol and an external backend, each on real private files.
const std = @import("std");
const sdk = @import("sdk");
const config = @import("config");
const host = @import("test_host.zig");
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Sandbox = sdk.Sandbox;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectError = testing.expectError;
const expectExecError = host.expectExecError;

test "guest: lists, copies, moves and removes private files" {
    var box = try Sandbox.create(gpa, io, .{});
    defer box.deinit();
    try host.expectRun(box.js,
        \\const fs = sandbox.fs
        \\await fs.mkdir({ path: 'dir/sub', recursive: true })
        \\await fs.writeFile({ path: 'dir/sub/x.txt', data: 'hello' })
        \\await fs.cp({ path: 'dir', dest: 'copy', recursive: true })
        \\const found = await fs.glob({ path: '**/*.txt' })
        \\await fs.rename({ path: 'copy/sub/x.txt', dest: 'copy/sub/y.txt' })
        \\const names = await fs.readdir({ path: 'copy/sub' })
        \\const typed = await fs.readdir({ path: 'copy', withFileTypes: true })
        \\const tmp = await fs.mkdtemp({ path: 'run-' })
        \\await fs.copyFile({ path: 'dir/sub/x.txt', dest: tmp + '/y' })
        \\const exclusive = await fs.copyFile({ path: 'dir/sub/x.txt', dest: tmp + '/y', mode: 1 })
        \\  .then(() => 'copied', e => e.message)
        \\await fs.truncate({ path: tmp + '/y', length: 2 })
        \\const stat = await fs.stat({ path: tmp + '/y' })
        \\const real = await fs.realpath({ path: 'dir' })
        \\await fs.unlink({ path: tmp + '/y' })
        \\await fs.rmdir({ path: tmp })
        \\await fs.rm({ path: 'copy', recursive: true })
        \\const gone = await fs.access({ path: 'copy' }).then(() => 'there', e => e.message)
        \\await fs.rm({ path: 'missing', force: true })
        \\text(JSON.stringify([found, names, typed, exclusive, stat, real, gone]))
    , "[[\"copy/sub/x.txt\",\"dir/sub/x.txt\"],[\"y.txt\"]," ++
        "[{\"name\":\"sub\",\"type\":\"directory\"}],\"Tool failed\",{\"size\":2,\"type\":\"file\"}," ++
        "\"/work/dir\",\"Tool failed\"]");
}

test "guest: reads and writes with flags, encodings, ranges and observations" {
    var box = try Sandbox.create(gpa, io, .{});
    defer box.deinit();
    try host.expectRun(box.js,
        \\const fs = sandbox.fs
        \\await fs.writeFile({ path: 'a', data: 'ab', flag: 'wx' })
        \\const again = await fs.writeFile({ path: 'a', data: 'x', flag: 'wx' })
        \\  .then(() => 'written', e => e.message)
        \\await fs.appendFile({ path: 'a', data: 'c' })
        \\await fs.writeFile({ path: 'a', data: 'd', flag: 'a' })
        \\const bytes = await fs.readFile({ path: 'a' })
        \\const range = await fs.readFile({ path: 'a', encoding: 'utf8', range: { offset: 1, length: 2 } })
        \\await fs.writeFile({ path: 'b', data: 'x', mode: 'create' })
        \\const created = await fs.writeFile({ path: 'b', data: 'y', flag: 'w', mode: 'create' })
        \\  .then(() => 'written', e => e.message)
        \\text(JSON.stringify([again, Array.from(bytes), range, created]))
    , "[\"Tool failed\",[97,98,99,100],\"bc\",\"Tool failed\"]");
    try host.expectRun(box.js,
        \\const fs = sandbox.fs
        \\const first = await fs.writeText({ path: 'n', text: 'one\ntwo\n' })
        \\const { file, text: whole } = await fs.readText({ path: 'n' })
        \\const line = await fs.readText({ path: 'n', startLine: 2, lineCount: 1 })
        \\const edit = await fs.edit({ file: line.file, oldText: 'two', newText: 'three' })
        \\const stale = await fs.writeText({ file, text: 'lost' })
        \\const none = await fs.edit({ file: (await fs.readText({ path: 'n' })).file,
        \\  oldText: 'zzz', newText: 'y' })
        \\const all = await fs.edit({ file: (await fs.readText({ path: 'n' })).file,
        \\  oldText: 'e', newText: 'E', replaceAll: true })
        \\const forged = await fs.writeText({ file: { ...file, version: 'x' }, text: 'q' })
        \\const both = await fs.writeText({ path: 'n', file, text: 'q' }).catch(e => e.message)
        \\text(JSON.stringify([first.status, whole, line.text, line.startLine, edit.status,
        \\  stale.status, none.status, all.status, forged.status, both,
        \\  await fs.readFile({ path: 'n', encoding: 'utf-8' })]))
    , "[\"committed\",\"one\\ntwo\\n\",\"two\\n\",2,\"committed\",\"conflict\",\"no-match\"," ++
        "\"committed\",\"conflict\",\"Tool failed\",\"onE\\nthrEE\\n\"]");
}

test "guest: decodes invalid UTF-8 as replacement characters like Node" {
    var box = try Sandbox.create(gpa, io, .{});
    defer box.deinit();
    // Each maximal invalid subpart becomes one U+FFFD, as Node's Buffer decodes it:
    // C3 | E0 | 80 | ED | A0 | 80 | F0 90 80 | F4 | 90 | 80 | 80 | FF | C0 | 80 | C1 | BF
    // makes 16, since C0 and C1 never start a sequence.
    const data = "A\xc3\xe0\x80\xed\xa0\x80\xf0\x90\x80\xf4\x90\x80\x80\xff" ++
        "\xc0\x80\xc1\xbfZ\xe2\x82\xac";
    _ = try box.fs.writeFile(.{ .path = "bad", .data = data });
    var run = try box.js.exec("text(await sandbox.fs.readFile({ path: 'bad', encoding: 'utf8' }))", .{});
    defer run.deinit();
    const r = "\xef\xbf\xbd";
    const four = r ++ r ++ r ++ r;
    try host.expectOnly(run, "A" ++ four ++ four ++ four ++ four ++ "Z\xe2\x82\xac");
    _ = try box.fs.writeFile(.{ .path = "\xff", .data = "" });
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    const listed = box.js.exec("await sandbox.fs.readdir({ path: '.' })", .{ .diagnostics = &diag });
    try expectExecError(error.Failed, listed);
    const failed = "Error: Tool failed";
    try expectEqualStrings(failed, diag.failure.?.message[0..failed.len]);
}

test "guest: refuses reads past the view's memory and malformed requests" {
    var box = try Sandbox.create(gpa, io, .{});
    defer box.deinit();
    const big = try gpa.alloc(u8, (2 << 20) + 1);
    defer gpa.free(big);
    @memset(big, 'a');
    _ = try box.fs.writeFile(.{ .path = "big", .data = big });
    // The Intl realm alone exceeds a 2 MiB heap.
    if (!config.intl) {
        const view = try box.scope(.{ .limits = .{ .memory_bytes = 2 << 20 } });
        try host.expectRun(
            view.js,
            "text(await sandbox.fs.readFile({ path: 'big' }).then(() => 'read', e => e.message))",
            "Tool failed",
        );
    }
    try host.expectRun(box.js,
        \\const results = []
        \\for (const input of [{}, { path: 1 }, { path: 'big', encoding: 'latin1' }])
        \\  results.push(await sandbox.fs.readFile(input).then(() => 'read', e => e.message))
        \\text(results.join())
    , "Tool failed,Tool failed,Tool failed");
}

test "node: serves fs and fs/promises from the private volume and follows the turn's grant" {
    if (!config.node) return error.SkipZigTest;
    var box = try Sandbox.create(gpa, io, .{ .files = &.{.{ .path = "/work/price", .data = "21" }} });
    defer box.deinit();
    try host.expectRun(box.js,
        \\const node = require('node:fs')
        \\const { readFile } = await import('node:fs/promises')
        \\node.mkdirSync('a/b', { recursive: true })
        \\node.writeFileSync('a/b/c', String(2 * Number(await readFile('price', 'utf8'))))
        \\node.appendFileSync('a/b/c', '!')
        \\node.renameSync('a/b/c', 'a/d')
        \\const entries = node.readdirSync('a', { withFileTypes: true })
        \\  .map(e => e.name + (e.isDirectory() ? '/' : ''))
        \\const missing = node.existsSync('nope')
        \\const dir = (() => { try { node.readFileSync('a') } catch (e) { return e.code } })()
        \\node.rmSync('a/b', { recursive: true })
        \\text(JSON.stringify([node.readFileSync('a/d', 'utf8'), entries, missing, dir,
        \\  node.readdirSync('a')]))
    , "[\"42!\",[\"b/\",\"d\"],false,\"EISDIR\",[\"d\"]]");
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var first = try session.exec("globalThis.node = require('node:fs'); node.writeFileSync('x', 'A')", .{});
    first.deinit();
    var denied = try session.exec("try { node.writeFileSync('x', 'B') } catch { text('denied') }", .{
        .tools = &.{"js"},
    });
    defer denied.deinit();
    try host.expectOnly(denied, "denied");
    var cell = try box.js.spawn("require('fs').appendFileSync('x', 'C')", .{});
    cell.deinit();
    var buf: [4]u8 = undefined;
    try expectEqualStrings("AC", try box.fs.readFile(.{ .path = "x", .buffer = &buf }));
}

test "node: commits synchronous writes to a stored volume" {
    // Native stores answer synchronously, unlike the asynchronous stores of JavaScript hosts.
    if (!config.node) return error.SkipZigTest;
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    {
        var box = try Sandbox.create(gpa, io, .{ .store = &store });
        defer box.deinit();
        try host.expectRun(box.js, "require('fs').writeFileSync('n', 'saved'); text(1)", "1");
    }
    var next = try Sandbox.restore(gpa, io, .{ .store = &store });
    defer next.deinit();
    var buf: [8]u8 = undefined;
    try expectEqualStrings("saved", try next.fs.readFile(.{ .path = "n", .buffer = &buf }));
}

const Memory = struct {
    entries: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    offline: bool = false,
    const directory = "\x00dir";

    fn get(ctx: ?*anyopaque) *Memory {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn deinit(self: *Memory) void {
        for (self.entries.keys(), self.entries.values()) |key, value| {
            gpa.free(key);
            if (value.ptr != directory.ptr) gpa.free(value);
        }
        self.entries.deinit(gpa);
    }

    fn put(self: *Memory, path: []const u8, value: []const u8) Sandbox.Filesystem.Failure!void {
        const owned = if (value.ptr == directory.ptr) value else gpa.dupe(u8, value) catch
            return error.Storage;
        const slot = self.entries.getOrPut(gpa, path) catch return error.Storage;
        if (slot.found_existing) {
            if (slot.value_ptr.*.ptr != directory.ptr) gpa.free(slot.value_ptr.*);
        } else slot.key_ptr.* = gpa.dupe(u8, path) catch return error.Storage;
        slot.value_ptr.* = owned;
    }

    fn read(ctx: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Sandbox.Filesystem.Failure!void {
        const value = get(ctx).entries.get(path) orelse return error.NotFound;
        if (value.ptr == directory.ptr) return error.IsDirectory;
        out.writeAll(value) catch return error.Storage;
    }

    fn write(ctx: ?*anyopaque, path: []const u8, data: []const u8) Sandbox.Filesystem.Failure!void {
        return get(ctx).put(path, data);
    }

    fn list(ctx: ?*anyopaque, path: []const u8, out: *Sandbox.Filesystem.Entries) Sandbox.Filesystem.Failure!void {
        for (get(ctx).entries.keys(), get(ctx).entries.values()) |key, value| {
            const slash = std.mem.lastIndexOfScalar(u8, key, '/').?;
            const parent = if (slash == 0) "/" else key[0..slash];
            if (!std.mem.eql(u8, parent, path)) continue;
            try out.add(key[slash + 1 ..], if (value.ptr == directory.ptr) .directory else .file);
        }
    }

    fn stat(ctx: ?*anyopaque, path: []const u8) Sandbox.Filesystem.Failure!Sandbox.Filesystem.Stat {
        const self = get(ctx);
        if (self.offline) return error.Storage;
        if (std.mem.eql(u8, path, "/")) return .{ .kind = .directory };
        const value = self.entries.get(path) orelse return error.NotFound;
        if (value.ptr == directory.ptr) return .{ .kind = .directory };
        return .{ .kind = .file, .size = value.len };
    }

    fn mkdir(ctx: ?*anyopaque, path: []const u8) Sandbox.Filesystem.Failure!void {
        return get(ctx).put(path, directory);
    }

    fn remove(ctx: ?*anyopaque, path: []const u8) Sandbox.Filesystem.Failure!void {
        const self = get(ctx);
        const entry = self.entries.fetchOrderedRemove(path) orelse return error.NotFound;
        gpa.free(entry.key);
        if (entry.value.ptr != directory.ptr) gpa.free(entry.value);
    }

    fn rename(ctx: ?*anyopaque, from: []const u8, to: []const u8) Sandbox.Filesystem.Failure!void {
        const self = get(ctx);
        const value = self.entries.get(from) orelse return error.NotFound;
        try self.put(to, value);
        try remove(ctx, from);
    }

    fn backend(self: *Memory) Sandbox.Filesystem.Backend {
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
};

test "backend: serves host files, guest sandbox.fs and Node fs from one backend" {
    var memory: Memory = .{};
    defer memory.deinit();
    var box = try Sandbox.create(gpa, io, .{
        .files = &.{.{ .path = "/work/seed", .data = "S" }},
        .tools = &.{sdk.fs(.{ .backend = memory.backend() })},
    });
    defer box.deinit();
    try expectEqualStrings("S", memory.entries.get("/seed").?);
    const node = if (config.node) "require('node:fs').appendFileSync('src/b', '+node')" else "";
    var run = try box.js.exec(
        \\await sandbox.fs.mkdir({ path: 'src/docs', recursive: true })
        \\await sandbox.fs.writeFile({ path: 'src/a', data: 'guest' })
        \\await sandbox.fs.rename({ path: 'src/a', dest: 'src/b' })
        \\
    ++ node ++
        \\
        \\text(JSON.stringify([await sandbox.fs.readdir({ path: 'src' }),
        \\  await sandbox.fs.readFile({ path: 'seed', encoding: 'utf8' })]))
    , .{});
    defer run.deinit();
    try host.expectOnly(run, "[[\"b\",\"docs\"],\"S\"]");
    try expectEqualStrings(if (config.node) "guest+node" else "guest", memory.entries.get("/src/b").?);
    // A write outside the sandbox reaches the next read.
    try memory.put("/seed", "outside");
    var buf: [16]u8 = undefined;
    try expectEqualStrings("outside", try box.fs.readFile(.{ .path = "seed", .buffer = &buf }));
    try box.fs.rm(.{ .path = "src", .recursive = true });
    try expectEqual(1, memory.entries.count());
    try expectError(error.NotFound, box.fs.access(.{ .path = "src" }));
    try memory.put("/seed", Memory.directory);
    try expectError(error.IsDirectory, box.fs.readFile(.{ .path = "seed", .buffer = &buf }));
    memory.offline = true;
    try expectError(error.Storage, box.fs.stat(.{ .path = "seed" }));
}

test "backend: keeps /tmp private even at a root of /tmp" {
    if (!config.node) return error.SkipZigTest;
    var memory: Memory = .{};
    defer memory.deinit();
    var box = try Sandbox.create(gpa, io, .{
        .tools = &.{sdk.fs(.{ .backend = memory.backend(), .root = "/tmp" })},
    });
    defer box.deinit();
    var session = try box.js.session.create(.{});
    defer session.deinit();
    var run = try session.exec(
        \\const out = []
        \\for (const path of ['/tmp/x', 'w'])
        \\  try { __zembedHost('fs', { op: 'write', path, data: 'eA==' }); out.push('ok') }
        \\  catch { out.push('no') }
        \\text(out.join())
    , .{});
    defer run.deinit();
    try host.expectOnly(run, "no,no");
    try expectEqual(0, memory.entries.count());
}

test "backend: keeps its root when the owner restores a session" {
    if (!config.node) return error.SkipZigTest;
    var memory: Memory = .{};
    defer memory.deinit();
    var box = try Sandbox.create(gpa, io, .{
        .files = &.{.{ .path = "/project/seed", .data = "21" }},
        .tools = &.{sdk.fs(.{ .backend = memory.backend(), .root = "/project" })},
    });
    defer box.deinit();
    const source = "await tools.stop(); " ++
        "text(require('fs').readFileSync('/project/seed', 'utf8'))";
    var bytes: std.Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    {
        var session = try box.js.session.create(.{});
        defer session.deinit();
        var turn = try session.spawn(source, .{});
        defer turn.deinit();
        try turn.snapshot(&bytes.writer);
    }
    var restored = try box.js.session.restore(bytes.written());
    defer restored.deinit();
    var turn = restored.current().?;
    try turn.resolve(.{ .id = 1 });
    try host.expectEvent(turn.state().events, 0, "21");
}
