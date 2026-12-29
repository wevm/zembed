//! Drive `guest_files.zig` through the public `sdk` module: every guest `tools.fs` action,
//! the Node `fs` workspace protocol and an external backend, each on real private files.
const std = @import("std");
const sdk = @import("sdk");
const config = @import("config");
const host = @import("test_host.zig");
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;
const Runtime = sdk.Runtime;
const expect = testing.expect;
const expectEqual = testing.expectEqual;
const expectEqualStrings = testing.expectEqualStrings;
const expectError = testing.expectError;
const expectExecError = host.expectExecError;

test "guest: lists, copies, moves and removes private files" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    try host.expectRun(box.js,
        \\const fs = tools.fs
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
        \\const { size, type } = await fs.stat({ path: tmp + '/y' })
        \\const stat = { size, type }
        \\const real = await fs.realpath({ path: 'dir' })
        \\await fs.unlink({ path: tmp + '/y' })
        \\await fs.rmdir({ path: tmp })
        \\await fs.rm({ path: 'copy', recursive: true })
        \\const gone = await fs.access({ path: 'copy' }).then(() => 'there', e => e.message)
        \\await fs.rm({ path: 'missing', force: true })
        \\text(JSON.stringify([found, names, typed, exclusive, stat, real, gone]))
    , "[[\"copy/sub/x.txt\",\"dir/sub/x.txt\"],[\"y.txt\"]," ++
        "[{\"name\":\"sub\",\"type\":\"directory\"}],\"EEXIST\",{\"size\":2,\"type\":\"file\"}," ++
        "\"/work/dir\",\"ENOENT\"]");
}

// A fixed runtime clock: 2023-11-14T22:13:20Z.
const clock = struct {
    const now = 1_700_000_000_000;

    fn wall(_: ?*anyopaque) f64 {
        return now;
    }

    fn monotonic(_: ?*anyopaque) f64 {
        return 5;
    }
};

test "metadata: stamps the runtime clock and stores modes, owners, times and links" {
    var box = try Runtime.create(gpa, io, .{
        .clock = .{ .wall = clock.wall, .monotonic = clock.monotonic },
        .files = &.{.{ .path = "/work/secret/key", .data = "k" }},
    });
    defer box.deinit();
    const fs = box.fs;
    _ = try fs.writeFile(.{ .path = "a", .data = "hi" });
    var stat = try fs.stat(.{ .path = "a" });
    try expectEqual(0o100644, stat.mode);
    try expectEqual(1, stat.nlink);
    try expectEqual(clock.now, stat.mtime_ms);
    try expectEqual(clock.now, stat.birthtime_ms);
    try fs.chmod(.{ .path = "a", .mode = 0o755 });
    try fs.chown(.{ .path = "a", .uid = 1000, .gid = 100 });
    try fs.utimes(.{ .path = "a", .atime_ms = 1_000, .mtime_ms = 1_234_567_890_123 });
    stat = try fs.stat(.{ .path = "a" });
    try expectEqual(0o100755, stat.mode);
    try expectEqual(1000, stat.uid);
    try expectEqual(100, stat.gid);
    try expectEqual(1_000, stat.atime_ms);
    try expectEqual(1_234_567_890_123, stat.mtime_ms);
    try expectEqual(clock.now, stat.ctime_ms);
    // A read follows the link and lstat describes the link itself.
    try fs.symlink(.{ .target = "a", .path = "l" });
    var buf: [8]u8 = undefined;
    try expectEqualStrings("hi", try fs.readFile(.{ .path = "l", .buffer = &buf }));
    try expectEqual(.file, (try fs.stat(.{ .path = "l" })).type);
    const link = try fs.lstat(.{ .path = "l" });
    try expectEqual(.symlink, link.type);
    try expectEqual(0o120777, link.mode);
    try expectEqual(1, link.size);
    try expectEqualStrings("a", try fs.readlink(.{ .path = "l", .buffer = &buf }));
    // lutimes sets the link's times and leaves its target's alone.
    try fs.lutimes(.{ .path = "l", .atime_ms = 2_000, .mtime_ms = 3_000 });
    try expectEqual(3_000, (try fs.lstat(.{ .path = "l" })).mtime_ms);
    try expectEqual(1_234_567_890_123, (try fs.stat(.{ .path = "l" })).mtime_ms);
    try expectError(error.InvalidPath, fs.readlink(.{ .path = "a", .buffer = &buf }));
    try fs.symlink(.{ .target = "y", .path = "x" });
    try fs.symlink(.{ .target = "/work/x", .path = "y" });
    try expectError(error.Loop, fs.readFile(.{ .path = "x", .buffer = &buf }));
    // Both names share the bytes, and a write through either stamps the clock again.
    try fs.link(.{ .path = "a", .dest = "b" });
    _ = try fs.appendFile(.{ .path = "b", .data = "!" });
    try expectEqualStrings("hi!", try fs.readFile(.{ .path = "a", .buffer = &buf }));
    stat = try fs.stat(.{ .path = "a" });
    try expectEqual(2, stat.nlink);
    try expectEqual(clock.now, stat.mtime_ms);
    try fs.rm(.{ .path = "b" });
    try expectEqual(1, (try fs.stat(.{ .path = "a" })).nlink);
    try fs.mkdir(.{ .path = "pub/sub", .recursive = true });
    try expectEqual(3, (try fs.stat(.{ .path = "pub" })).nlink);
    try fs.symlink(.{ .target = "/work/secret/key", .path = "pub/key" });
    try fs.symlink(.{ .target = "../../etc/passwd", .path = "pub/etc" });
    try fs.symlink(.{ .target = "sub", .path = "pub/dir" });
    // A link never reaches past the view's grant or the volume's root.
    const view = try box.scope(.{
        .permissions = .{ .read = &.{"/work/pub"}, .write = &.{"/work/pub"} },
    });
    try expectError(error.Denied, view.fs.readFile(.{ .path = "/work/pub/key", .buffer = &buf }));
    try expectError(error.Denied, view.fs.writeFile(.{ .path = "/work/pub/key", .data = "x" }));
    try expectError(error.Denied, view.fs.stat(.{ .path = "/work/pub/etc" }));
    try expectEqual(.symlink, (try view.fs.lstat(.{ .path = "/work/pub/key" })).type);
    _ = try view.fs.writeFile(.{ .path = "/work/pub/dir/n", .data = "N" });
    try expectEqualStrings("N", try fs.readFile(.{ .path = "pub/sub/n", .buffer = &buf }));
    var names: [64]u8 = undefined;
    var it = try view.fs.readdirWithFileTypes(.{ .path = "/work/pub", .buffer = &names });
    try expectEqual(.symlink, (try it.next()).?.type);
}

test "metadata: survives a store and keeps guarded edits working" {
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    {
        var box = try Runtime.create(gpa, io, .{
            .clock = .{ .wall = clock.wall, .monotonic = clock.monotonic },
            .files = &.{.{ .path = "/work/run.sh", .data = "echo one\n" }},
            .store = &store,
        });
        defer box.deinit();
        try box.fs.chmod(.{ .path = "run.sh", .mode = 0o700 });
        try box.fs.utimes(.{ .path = "run.sh", .atime_ms = 5, .mtime_ms = 6 });
        try box.fs.mkdir(.{ .path = "bin" });
        try box.fs.chmod(.{ .path = "bin", .mode = 0o750 });
        try box.fs.symlink(.{ .target = "../run.sh", .path = "bin/run" });
        try box.fs.link(.{ .path = "run.sh", .dest = "bin/hard" });
        try box.fs.chown(.{ .path = "bin/hard", .uid = 7, .gid = 8 });
    }
    var next = try Runtime.restore(gpa, io, .{
        .clock = .{ .wall = clock.wall, .monotonic = clock.monotonic },
        .store = &store,
    });
    defer next.deinit();
    const fs = next.fs;
    const stat = try fs.stat(.{ .path = "bin/run" });
    try expectEqual(0o100700, stat.mode);
    try expectEqual(5, stat.atime_ms);
    try expectEqual(6, stat.mtime_ms);
    try expectEqual(2, stat.nlink);
    try expectEqual(7, stat.uid);
    try expectEqual(8, stat.gid);
    try expectEqual(0o040750, (try fs.stat(.{ .path = "bin" })).mode);
    try expectEqual(0o120777, (try fs.lstat(.{ .path = "bin/run" })).mode);
    var buf: [16]u8 = undefined;
    try expectEqualStrings("../run.sh", try fs.readlink(.{ .path = "bin/run", .buffer = &buf }));
    // An observation through the link names the target, which a guarded edit then changes.
    const text = try fs.readText(.{ .path = "bin/run", .buffer = &buf });
    try expectEqualStrings("/work/run.sh", text.file.path);
    try expect(try fs.edit(.{ .file = text.file, .old_text = "one", .new_text = "two" }) ==
        .committed);
    try expectEqualStrings("echo two\n", try fs.readFile(.{ .path = "bin/hard", .buffer = &buf }));
    try expectEqual(clock.now, (try fs.stat(.{ .path = "run.sh" })).mtime_ms);
}

test "guest: reads and writes with flags, encodings, ranges and observations" {
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    try host.expectRun(box.js,
        \\const fs = tools.fs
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
    , "[\"EEXIST\",[97,98,99,100],\"bc\",\"EEXIST\"]");
    try host.expectRun(box.js,
        \\const fs = tools.fs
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
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    // Each maximal invalid subpart becomes one U+FFFD, as Node's Buffer decodes it:
    // C3 | E0 | 80 | ED | A0 | 80 | F0 90 80 | F4 | 90 | 80 | 80 | FF | C0 | 80 | C1 | BF
    // makes 16, since C0 and C1 never start a sequence.
    const data = "A\xc3\xe0\x80\xed\xa0\x80\xf0\x90\x80\xf4\x90\x80\x80\xff" ++
        "\xc0\x80\xc1\xbfZ\xe2\x82\xac";
    _ = try box.fs.writeFile(.{ .path = "bad", .data = data });
    var run = try box.js.exec("text(await tools.fs.readFile({ path: 'bad', encoding: 'utf8' }))", .{});
    defer run.deinit();
    const r = "\xef\xbf\xbd";
    const four = r ++ r ++ r ++ r;
    try host.expectOnly(run, "A" ++ four ++ four ++ four ++ four ++ "Z\xe2\x82\xac");
    _ = try box.fs.writeFile(.{ .path = "\xff", .data = "" });
    var diag = sdk.Diagnostics.init(gpa);
    defer diag.deinit();
    const listed = box.js.exec("await tools.fs.readdir({ path: '.' })", .{ .diagnostics = &diag });
    try expectExecError(error.Failed, listed);
    const failed = "Error: Tool failed";
    try expectEqualStrings(failed, diag.failure.?.message[0..failed.len]);
}

test "guest: refuses reads past the view's memory and malformed requests" {
    var box = try Runtime.create(gpa, io, .{});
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
            "text(await tools.fs.readFile({ path: 'big' }).then(() => 'read', e => e.message))",
            "Limit",
        );
    }
    try host.expectRun(box.js,
        \\const results = []
        \\for (const input of [{}, { path: 1 }, { path: 'big', encoding: 'latin1' }])
        \\  results.push(await tools.fs.readFile(input).then(() => 'read', e => e.message))
        \\text(results.join())
    , "Tool failed,Tool failed,Tool failed");
    // An option is a string as Node names it, never an enum index or a null range, as in the
    // TypeScript guest route. A null flag selects the default, as TypeScript's `??` does.
    try host.expectRun(box.js,
        \\const m = (p) => p.then(() => 'ok', e => e.message)
        \\text([await m(tools.fs.readFile({ path: 'big', range: null })),
        \\  await m(tools.fs.readFile({ path: 'big', encoding: 1 })),
        \\  await m(tools.fs.writeFile({ path: 'n', data: 'x', flag: 5 })),
        \\  await m(tools.fs.writeFile({ path: 'n', data: 'x', flag: null }))].join())
    , "Tool failed,Tool failed,Tool failed,ok");
}

test "node: serves fs and fs/promises from the private volume and follows the turn's grant" {
    if (!config.node) return error.SkipZigTest;
    var box = try Runtime.create(gpa, io, .{ .files = &.{.{ .path = "/work/price", .data = "21" }} });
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

test "node: sees the volume's metadata and stamps the cell's clock" {
    if (!config.node) return error.SkipZigTest;
    var box = try Runtime.create(gpa, io, .{
        .clock = .{ .wall = clock.wall, .monotonic = clock.monotonic },
        .files = &.{.{ .path = "/work/a", .data = "hi" }},
    });
    defer box.deinit();
    try box.fs.chmod(.{ .path = "a", .mode = 0o755 });
    try box.fs.symlink(.{ .target = "a", .path = "l" });
    try box.fs.link(.{ .path = "a", .dest = "b" });
    // 0o100755 and 0o120777 are 33261 and 41471, and the runtime clock reads 1.7e12.
    try host.expectRun(box.js,
        \\const fs = require('node:fs')
        \\const s = fs.statSync('l'), l = fs.lstatSync('l')
        \\fs.symlinkSync('b', 'm'); fs.chmodSync('b', 0o600); fs.utimesSync('a', 1, 2)
        \\fs.chownSync('a', 5, 6); fs.writeFileSync('c', 'x'); fs.linkSync('c', 'd')
        \\fs.symlinkSync('p', 'q'); fs.symlinkSync('q', 'p')
        \\const loop = (() => { try { fs.readFileSync('p') } catch (e) { return e.code } })()
        \\text(JSON.stringify([s.mode, s.nlink, s.mtimeMs, s.isSymbolicLink(), l.mode,
        \\  l.isSymbolicLink(), fs.readlinkSync('l'), fs.readFileSync('m', 'utf8'), loop,
        \\  fs.statSync('d').nlink]))
    , "[33261,2,1700000000000,false,41471,true,\"a\",\"hi\",\"ELOOP\",2]");
    var buf: [8]u8 = undefined;
    try expectEqualStrings("b", try box.fs.readlink(.{ .path = "m", .buffer = &buf }));
    const stat = try box.fs.stat(.{ .path = "b" });
    try expectEqual(0o100600, stat.mode);
    try expectEqual(5, stat.uid);
    try expectEqual(6, stat.gid);
    try expectEqual(1000, stat.atime_ms);
    try expectEqual(2000, stat.mtime_ms);
    // A deterministic cell stamps its own clock, which a replay repeats. The clock never reads
    // earlier than `started_at`, which is past the runtime clock's 1.7e12.
    var cell = try box.js.spawn("require('fs').writeFileSync('e', 'x')", .{
        .deterministic = .{ .seed = 1, .started_at = 1_800_000_000_000 },
    });
    cell.deinit();
    try expectEqual(1_800_000_000_000, (try box.fs.stat(.{ .path = "e" })).mtime_ms);
}

test "node: replay reads the original file and never repeats a synchronous append" {
    if (!config.node) return error.SkipZigTest;
    var box = try Runtime.create(gpa, io, .{});
    defer box.deinit();
    _ = try box.fs.writeFile(.{ .path = "log", .data = "A" });
    const source =
        \\const fs = require('fs')
        \\const before = fs.readFileSync('log', 'utf8')
        \\fs.appendFileSync('log', 'B')
        \\await tools.review(before)
    ;
    const seed: sdk.Deterministic = .{ .seed = 7, .started_at = 1000 };
    var cell = try box.js.spawn(source, .{ .deterministic = seed });
    defer cell.deinit();
    var answers = cell.takeAnswers();
    defer answers.deinit();
    _ = try box.fs.appendFile(.{ .path = "log", .data = "C" });
    const replay: sdk.Options = .{ .deterministic = seed, .answers = answers.items, .id = "replay-1" };
    var again = try box.js.spawn(source, replay);
    defer again.deinit();
    try expectEqualStrings("\"A\"", again.state().pending[0].input);
    try expectError(error.Diverged, box.js.spawn(
        \\require('fs').appendFileSync('log', 'X')
    , replay));
    var buf: [8]u8 = undefined;
    try expectEqualStrings("ABC", try box.fs.readFile(.{ .path = "log", .buffer = &buf }));
}

test "node: commits synchronous writes to a stored volume" {
    // Native stores answer synchronously, unlike the asynchronous stores of JavaScript hosts.
    if (!config.node) return error.SkipZigTest;
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    {
        var box = try Runtime.create(gpa, io, .{ .store = &store });
        defer box.deinit();
        try host.expectRun(box.js, "require('fs').writeFileSync('n', 'saved'); text(1)", "1");
    }
    var next = try Runtime.restore(gpa, io, .{ .store = &store });
    defer next.deinit();
    var buf: [8]u8 = undefined;
    try expectEqualStrings("saved", try next.fs.readFile(.{ .path = "n", .buffer = &buf }));
}

const Memory = struct {
    entries: std.StringArrayHashMapUnmanaged([]const u8) = .empty,
    offline: bool = false,
    /// Reads and stats below the root that answer `Pending` first, as a lazy backend does
    /// before its answer lands.
    pending: u32 = 0,
    /// Every read and every stat below the root, including the ones that answer `Pending`.
    calls: u32 = 0,
    /// Every read, so a test can count the files that loaded.
    reads: u32 = 0,
    /// Permission bits by path, which `stat` reports. The keys outlive the backend.
    modes: std.StringArrayHashMapUnmanaged(u32) = .empty,
    /// Paths whose bytes hold a symbolic link's target. The keys outlive the backend.
    links: std.StringArrayHashMapUnmanaged(void) = .empty,
    /// The modification time `stat` reports for every entry, in nanoseconds.
    mtime: ?i64 = null,
    /// The operation ID of the current request, and each change as `ID op path` lines.
    operation: []const u8 = "",
    changes: std.ArrayList(u8) = .empty,
    /// Set by each read, so a test learns that a script reached its read.
    opened: ?*std.Io.Event = null,
    /// Awaited by each read before it answers, so a test acts while the script is inside it.
    proceed: ?*std.Io.Event = null,
    const directory = "\x00dir";

    fn get(ctx: ?*anyopaque) *Memory {
        return @ptrCast(@alignCast(ctx.?));
    }

    fn deinit(self: *Memory) void {
        self.changes.deinit(gpa);
        self.modes.deinit(gpa);
        self.links.deinit(gpa);
        for (self.entries.keys(), self.entries.values()) |key, value| {
            gpa.free(key);
            if (value.ptr != directory.ptr) gpa.free(value);
        }
        self.entries.deinit(gpa);
    }

    fn put(self: *Memory, path: []const u8, value: []const u8) Runtime.Filesystem.Failure!void {
        const owned = if (value.ptr == directory.ptr) value else gpa.dupe(u8, value) catch
            return error.Storage;
        const slot = self.entries.getOrPut(gpa, path) catch return error.Storage;
        if (slot.found_existing) {
            if (slot.value_ptr.*.ptr != directory.ptr) gpa.free(slot.value_ptr.*);
        } else slot.key_ptr.* = gpa.dupe(u8, path) catch return error.Storage;
        slot.value_ptr.* = owned;
    }

    fn read(ctx: ?*anyopaque, path: []const u8, out: *std.Io.Writer) Runtime.Filesystem.Failure!void {
        const self = get(ctx);
        self.calls += 1;
        self.reads += 1;
        if (self.opened) |opened| opened.set(io);
        if (self.proceed) |proceed| proceed.waitTimeout(io, host.timeout) catch return error.Storage;
        if (self.pending > 0) {
            self.pending -= 1;
            return error.Pending;
        }
        const value = self.entries.get(path) orelse return error.NotFound;
        if (value.ptr == directory.ptr) return error.IsDirectory;
        out.writeAll(value) catch return error.Storage;
    }

    fn write(ctx: ?*anyopaque, path: []const u8, data: []const u8) Runtime.Filesystem.Failure!void {
        try get(ctx).note("write", path);
        return get(ctx).put(path, data);
    }

    fn operate(ctx: ?*anyopaque, id: []const u8) void {
        get(ctx).operation = id;
    }

    fn note(self: *Memory, op: []const u8, path: []const u8) Runtime.Filesystem.Failure!void {
        self.changes.print(gpa, "{s} {s} {s}\n", .{ self.operation, op, path }) catch return error.Storage;
    }

    fn list(ctx: ?*anyopaque, path: []const u8, out: *Runtime.Filesystem.Entries) Runtime.Filesystem.Failure!void {
        for (get(ctx).entries.keys(), get(ctx).entries.values()) |key, value| {
            const slash = std.mem.lastIndexOfScalar(u8, key, '/').?;
            const parent = if (slash == 0) "/" else key[0..slash];
            if (!std.mem.eql(u8, parent, path)) continue;
            try out.add(key[slash + 1 ..], get(ctx).kindOf(key, value));
        }
    }

    fn kindOf(self: *Memory, path: []const u8, value: []const u8) Runtime.Filesystem.Kind {
        if (value.ptr == directory.ptr) return .directory;
        return if (self.links.contains(path)) .link else .file;
    }

    fn stat(ctx: ?*anyopaque, path: []const u8) Runtime.Filesystem.Failure!Runtime.Filesystem.Stat {
        const self = get(ctx);
        if (self.offline) return error.Storage;
        if (!std.mem.eql(u8, path, "/")) self.calls += 1;
        if (self.pending > 0 and !std.mem.eql(u8, path, "/")) {
            self.pending -= 1;
            return error.Pending;
        }
        if (std.mem.eql(u8, path, "/")) return .{ .kind = .directory };
        const value = self.entries.get(path) orelse return error.NotFound;
        const kind = self.kindOf(path, value);
        const size = if (kind == .directory) 0 else value.len;
        return .{ .kind = kind, .size = size, .mode = self.modes.get(path), .mtime = self.mtime };
    }

    fn mkdir(ctx: ?*anyopaque, path: []const u8) Runtime.Filesystem.Failure!void {
        try get(ctx).note("mkdir", path);
        return get(ctx).put(path, directory);
    }

    fn remove(ctx: ?*anyopaque, path: []const u8) Runtime.Filesystem.Failure!void {
        try get(ctx).note("remove", path);
        return drop(get(ctx), path);
    }

    fn rename(ctx: ?*anyopaque, from: []const u8, to: []const u8) Runtime.Filesystem.Failure!void {
        const self = get(ctx);
        try self.note("rename", from);
        const value = self.entries.get(from) orelse return error.NotFound;
        try self.put(to, value);
        try drop(self, from);
    }

    fn drop(self: *Memory, path: []const u8) Runtime.Filesystem.Failure!void {
        const entry = self.entries.fetchOrderedRemove(path) orelse return error.NotFound;
        gpa.free(entry.key);
        if (entry.value.ptr != directory.ptr) gpa.free(entry.value);
    }

    fn backend(self: *Memory) Runtime.Filesystem.Backend {
        return .{
            .context = self,
            .read = read,
            .write = write,
            .list = list,
            .stat = stat,
            .mkdir = mkdir,
            .remove = remove,
            .rename = rename,
            .operation = operate,
        };
    }
};

test "backend: serves host files, guest tools.fs and Node fs from one backend" {
    var memory: Memory = .{};
    defer memory.deinit();
    var box = try Runtime.create(gpa, io, .{
        .files = &.{.{ .path = "/work/seed", .data = "S" }},
        .tools = &.{sdk.fs(.{ .backend = memory.backend() })},
    });
    defer box.deinit();
    try expectEqualStrings("S", memory.entries.get("/seed").?);
    const node = if (config.node) "require('node:fs').appendFileSync('src/b', '+node')" else "";
    var run = try box.js.exec(
        \\await tools.fs.mkdir({ path: 'src/docs', recursive: true })
        \\await tools.fs.writeFile({ path: 'src/a', data: 'guest' })
        \\await tools.fs.rename({ path: 'src/a', dest: 'src/b' })
        \\
    ++ node ++
        \\
        \\text(JSON.stringify([await tools.fs.readdir({ path: 'src' }),
        \\  await tools.fs.readFile({ path: 'seed', encoding: 'utf8' })]))
    , .{});
    defer run.deinit();
    try host.expectOnly(run, "[[\"b\",\"docs\"],\"S\"]");
    try expectEqualStrings(if (config.node) "guest+node" else "guest", memory.entries.get("/src/b").?);
    // A write outside the runtime reaches the next read.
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
    var nested = try box.js.spawn(
        \\await tools.js.exec("await tools.fs.stat('seed')").catch(() => 'offline')
        \\await tools.publish()
    , .{});
    defer nested.deinit();
    try expectError(error.Storage, nested.next());
    try expectError(error.Closed, nested.checkpoint());
}

test "backend: a ranged read continues from one fetch and a read from the start fetches again" {
    var memory: Memory = .{};
    defer memory.deinit();
    try memory.put("/log", "abcdefgh");
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.fs(.{ .backend = memory.backend() })} });
    defer box.deinit();
    var buf: [4]u8 = undefined;
    try expectEqualStrings("abcd", try box.fs.readFile(.{ .path = "log", .buffer = &buf }));
    try expectEqualStrings("efgh", try box.fs.readFile(.{ .path = "log", .offset = 4, .buffer = &buf }));
    try expectEqual(1, memory.reads);
    // A change outside the runtime reaches the next read from the start.
    try memory.put("/log", "ABCDEFGH");
    try expectEqualStrings("ABCD", try box.fs.readFile(.{ .path = "log", .buffer = &buf }));
    try expectEqualStrings("EFGH", try box.fs.readFile(.{ .path = "log", .offset = 4, .buffer = &buf }));
    // A write through the runtime reaches the next read at any offset.
    _ = try box.fs.writeFile(.{ .path = "log", .data = "12345678" });
    try expectEqualStrings("5678", try box.fs.readFile(.{ .path = "log", .offset = 4, .buffer = &buf }));
}

test "backend: head, tail and sed read a large file in chunks from one fetch" {
    var memory: Memory = .{};
    defer memory.deinit();
    // The lines 1 to 100000 take 588,895 bytes, so each end below spans several chunks.
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(gpa);
    for (1..100_001) |n| try lines.print(gpa, "{d}\n", .{n});
    try memory.put("/n", lines.items);
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.sh(), sdk.fs(.{ .backend = memory.backend() }) },
    });
    defer box.deinit();
    // Line 30000 ends at byte 168,894, past the first chunk of 131,072.
    var run = try box.sh.exec(
        \\head -n 30000 n | tail -n 1; tail -n 40000 n | head -n 1; tail -c 7 n
        \\head -c 200000 n | wc -c; sed -n '29999,30001p;30001q' n; sed -n '$=' n
    );
    defer run.deinit();
    try expectEqualStrings("30000\n60001\n100000\n200000\n29999\n30000\n30001\n100000\n", run.stdout);
    // Each read from the start fetches the file again: the heads and each sed.
    try expectEqual(4, memory.reads);
}

test "backend: each change carries the operation ID of the guest call that makes it" {
    if (!config.node) return error.SkipZigTest;
    var memory: Memory = .{};
    defer memory.deinit();
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{ .backend = memory.backend() }) },
    });
    defer box.deinit();
    // Node changes number on in the cell, `tools.fs` takes its call's ID, and a child's
    // Node changes number under its `js.exec` call.
    var cell = try box.js.spawn(
        \\const fs = require('node:fs')
        \\fs.writeFileSync('a', '1')
        \\await tools.fs.writeFile({ path: 'b', data: '2' })
        \\fs.renameSync('a', 'c')
        \\await tools.js.exec("require('node:fs').mkdirSync('d')")
        \\fs.rmSync('b')
    , .{ .id = "turn-o" });
    defer cell.deinit();
    while (try cell.next()) |_| return error.TestUnexpectedResult;
    try expectEqual(.ok, cell.state().status);
    // A host's own call is outside any journaled call.
    _ = try box.fs.writeFile(.{ .path = "e", .data = "5" });
    try expectEqualStrings(
        \\turn-o#1 write /a
        \\turn-o/1 write /b
        \\turn-o#2 rename /a
        \\turn-o/2#1 mkdir /d
        \\turn-o#3 remove /b
        \\ write /e
        \\
    , memory.changes.items);
}

test "mounts: a failed lookup cannot release a fallback command to the host" {
    var memory: Memory = .{};
    defer memory.deinit();
    var read_only = memory.backend();
    read_only.write = null;
    read_only.mkdir = null;
    read_only.remove = null;
    read_only.rename = null;
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.sh(), sdk.fs(.{ .mounts = &.{.{
            .path = "/repo",
            .backend = read_only,
        }} }) },
        .cwd = "/repo",
    });
    defer box.deinit();
    const source = "test -e seed || publish";
    var online = try box.sh.spawn(source, .{});
    defer online.deinit();
    try expectEqualStrings("sh.command", (try online.next()).?.pending[0].tool);
    memory.offline = true;
    try expectError(error.Storage, box.sh.spawn(source, .{}));
}

test "backend: keeps /tmp private even at a root of /tmp" {
    if (!config.node) return error.SkipZigTest;
    var memory: Memory = .{};
    defer memory.deinit();
    var box = try Runtime.create(gpa, io, .{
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
    var box = try Runtime.create(gpa, io, .{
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

test "mounts: route each path to its longest whole-segment mount beside the tree" {
    var app: Memory = .{};
    defer app.deinit();
    var docs: Memory = .{};
    defer docs.deinit();
    try app.put("/a.ts", "A");
    var box = try Runtime.create(gpa, io, .{
        .files = &.{.{ .path = "/work/seed", .data = "S" }},
        .tools = &.{sdk.fs(.{ .mounts = &.{
            .{ .path = "/repos/app", .backend = app.backend() },
            .{ .path = "/repos/app/docs", .backend = docs.backend() },
        } })},
        .cwd = "/repos/app",
    });
    defer box.deinit();
    var buf: [64]u8 = undefined;
    try expectEqualStrings("A", try box.fs.readFile(.{ .path = "a.ts", .buffer = &buf }));
    _ = try box.fs.writeFile(.{ .path = "docs/guide.md", .data = "D" });
    try expectEqualStrings("D", docs.entries.get("/guide.md").?);
    try expectEqual(null, app.entries.get("/docs/guide.md"));
    // Each mount point appears in its parent's listing, and a parent above holds only them.
    var names = try box.fs.readdir(.{ .path = "/repos/app", .buffer = &buf });
    try expectEqualStrings("a.ts", names.next().?);
    try expectEqualStrings("docs", names.next().?);
    try expectEqual(null, names.next());
    try box.fs.access(.{ .path = "/repos" });
    try expectEqualStrings("S", try box.fs.readFile(.{ .path = "/work/seed", .buffer = &buf }));
    // A rename across mounts, or out to the tree, fails before either side changes.
    try expectError(error.CrossDevice, box.fs.rename(.{ .path = "a.ts", .dest = "/work/a.ts" }));
    try expectError(error.CrossDevice, box.fs.rename(.{ .path = "docs/guide.md", .dest = "g.md" }));
    try expectEqualStrings("A", app.entries.get("/a.ts").?);
    try expectEqualStrings("D", docs.entries.get("/guide.md").?);
    // A copy across mounts reads one side and writes the other.
    try box.fs.copyFile(.{ .path = "docs/guide.md", .dest = "/work/guide.md" });
    try expectEqualStrings("D", try box.fs.readFile(.{ .path = "/work/guide.md", .buffer = &buf }));
    const exclusive: Runtime.Files.CopyFile = .{ .path = "a.ts", .dest = "/work/seed", .exclusive = true };
    try expectError(error.Exists, box.fs.copyFile(exclusive));
    // A mount point, and any directory that holds one, never moves or goes. A directory
    // above every grant refuses first.
    try expectError(error.Busy, box.fs.rm(.{ .path = "docs", .recursive = true }));
    try expectError(error.Denied, box.fs.rm(.{ .path = "/repos", .recursive = true }));
    try expectError(error.Busy, box.fs.rename(.{ .path = "/repos/app", .dest = "/repos/old" }));
    try expectError(error.Busy, box.fs.rename(.{ .path = "a.ts", .dest = "docs" }));
    try expectEqualStrings("D", docs.entries.get("/guide.md").?);
    // `/repos/app` never matches `/repos/application`, which no mount serves.
    try expectError(error.Denied, box.fs.writeFile(.{ .path = "/repos/application", .data = "x" }));
    try expectEqual(1, app.entries.count());
    const node = if (config.node)
        \\const fs = require('node:fs')
        \\try { fs.renameSync('a.ts', '/work/a.ts') } catch (e) { codes.push(e.code) }
        \\try { fs.rmSync('docs', { recursive: true }) } catch (e) { codes.push(e.code) }
        \\codes.push(...fs.readdirSync('/repos'))
        \\
    else
        \\codes.push('EXDEV', 'EBUSY', 'app')
        \\
    ;
    try host.expectRun(box.js,
        \\const codes = []
        \\for (const call of [() => tools.fs.rename({ path: 'a.ts', dest: '/work/a.ts' }),
        \\  () => tools.fs.rm({ path: 'docs', recursive: true })])
        \\  try { await call() } catch (e) { codes.push(e.code) }
        \\
    ++ node ++
        \\text(JSON.stringify([codes, await tools.fs.readdir({ path: '/' })]))
    , "[[\"EXDEV\",\"EBUSY\",\"EXDEV\",\"EBUSY\",\"app\"],[\"repos\",\"work\"]]");
}

test "mounts: exclude a lone backend and a store" {
    var memory: Memory = .{};
    defer memory.deinit();
    const mounts: []const Runtime.Filesystem.Mount = &.{
        .{ .path = "/repo", .backend = memory.backend() },
    };
    try expectError(error.Unsupported, Runtime.create(gpa, io, .{
        .tools = &.{sdk.fs(.{ .backend = memory.backend(), .mounts = mounts })},
    }));
    var store = try sdk.stores.memory(gpa, io);
    defer store.deinit();
    try expectError(error.Unsupported, Runtime.create(gpa, io, .{
        .store = &store,
        .tools = &.{sdk.fs(.{ .mounts = mounts })},
    }));
    try expectError(error.InvalidPath, Runtime.create(gpa, io, .{
        .tools = &.{sdk.fs(.{ .mounts = &.{.{ .path = "/", .backend = memory.backend() }} })},
    }));
}

// A store that refuses every head swap after the first `allowed`.
const Gate = struct {
    inner: *sdk.stores.Store,
    allowed: u32 = std.math.maxInt(u32),
    swaps: u32 = 0,

    const vtable: sdk.stores.Store.VTable = .{
        .load = load,
        .readBlock = readBlock,
        .writeBlocks = writeBlocks,
        .compareExchange = compareExchange,
        .close = close,
    };

    fn of(ctx: *anyopaque) *Gate {
        return @ptrCast(@alignCast(ctx));
    }

    fn store(self: *Gate) sdk.stores.Store {
        return .{ .context = self, .key = self.inner.key, .vtable = &vtable };
    }

    fn load(ctx: *anyopaque, a: std.mem.Allocator, id: []const u8) sdk.stores.Error!?sdk.stores.Store.Head {
        const inner = of(ctx).inner;
        return inner.vtable.load(inner.context, a, id);
    }

    fn readBlock(ctx: *anyopaque, a: std.mem.Allocator, id: []const u8, key: sdk.stores.Digest) sdk.stores.Error![]const u8 {
        const inner = of(ctx).inner;
        return inner.vtable.readBlock(inner.context, a, id, key);
    }

    fn writeBlocks(ctx: *anyopaque, id: []const u8, blocks: []const sdk.stores.Block) sdk.stores.Error!void {
        const inner = of(ctx).inner;
        return inner.vtable.writeBlocks(inner.context, id, blocks);
    }

    fn compareExchange(
        ctx: *anyopaque,
        id: []const u8,
        token: u64,
        head: []const u8,
        blocks: []const sdk.stores.Block,
    ) sdk.stores.Error!sdk.stores.Store.Exchange {
        const self = of(ctx);
        if (self.swaps >= self.allowed) return error.Storage;
        self.swaps += 1;
        return self.inner.vtable.compareExchange(self.inner.context, id, token, head, blocks);
    }

    fn close(_: *anyopaque) void {}
};

fn versioned(comptime text: []const u8) *const fn (?*anyopaque, *std.Io.Writer) Runtime.Filesystem.Failure!void {
    return struct {
        fn version(_: ?*anyopaque, out: *std.Io.Writer) Runtime.Filesystem.Failure!void {
            out.writeAll(text) catch return error.Storage;
        }
    }.version;
}

fn readOnly(memory: *Memory, comptime version: []const u8) Runtime.Filesystem.Backend {
    var lower = memory.backend();
    lower.write = null;
    lower.mkdir = null;
    lower.remove = null;
    lower.rename = null;
    lower.version = versioned(version);
    return lower;
}

fn readBack(box: *Runtime, path: []const u8, buf: []u8) []const u8 {
    return box.fs.readFile(.{ .path = path, .buffer = buf }) catch |err| @errorName(err);
}

test "lazy files: a script waits on an unloaded file, and a replay never loads it again" {
    var repo: Memory = .{};
    defer repo.deinit();
    try repo.put("/a.txt", "lazy\n");
    // 3 MiB that are no text. A list of numbers would spell them in more than the 8 MiB a
    // script's journal holds. Coreutils' `md5sum` gave the digest.
    const binary = try gpa.alloc([3]u8, 1 << 20);
    defer gpa.free(binary);
    @memset(binary, "\xfe\x00A".*);
    try repo.put("/data.bin", @ptrCast(binary));
    const mounts: []const Runtime.Filesystem.Mount = &.{.{ .path = "/repo", .backend = readOnly(&repo, "A") }};
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.sh(), sdk.python(), sdk.fs(.{ .mounts = mounts }) },
        .cwd = "/repo",
    });
    defer box.deinit();
    const seed: sdk.Deterministic = .{ .seed = 3, .started_at = 0 };
    const cases = [_]struct { shell: bool, source: []const u8, value: []const u8 }{
        .{ .shell = true, .source = "cat a.txt; echo after >> /work/log", .value =
        \\{"exitCode":0,"stderr":"","stdout":"lazy\n"}
        },
        .{ .shell = true, .source = "md5sum data.bin", .value =
        \\{"exitCode":0,"stderr":"","stdout":"92b59ac906b40b23e2e8ccfe007f628d  data.bin\n"}
        },
        .{ .shell = false, .source = "print(open('a.txt').read(), end='')", .value =
        \\{"exitCode":0,"stderr":"","stdout":"lazy\n"}
        },
    };
    for (cases) |case| {
        // The first three backend calls answer Pending, twice for one stat. The script waits
        // on each, then reads the landed answers.
        repo.pending = 3;
        repo.calls = 0;
        var cell = if (case.shell)
            try box.sh.spawn(case.source, .{ .deterministic = seed })
        else
            try box.py.spawn(case.source, .{ .deterministic = seed });
        defer cell.deinit();
        try expect(try cell.next() == null);
        try expectEqualStrings(case.value, cell.state().value.?);
        try expectEqual(0, repo.pending);
        var answers = cell.takeAnswers();
        defer answers.deinit();
        // A fresh runtime whose backend never answers replays the run from its answers.
        var other: Memory = .{};
        defer other.deinit();
        try other.put("/a.txt", "lazy\n");
        try other.put("/data.bin", @ptrCast(binary));
        other.pending = std.math.maxInt(u32);
        const replayed: []const Runtime.Filesystem.Mount = &.{.{ .path = "/repo", .backend = readOnly(&other, "A") }};
        var next = try Runtime.create(gpa, io, .{
            .tools = &.{ sdk.sh(), sdk.python(), sdk.fs(.{ .mounts = replayed }) },
            .cwd = "/repo",
        });
        defer next.deinit();
        var replay = if (case.shell)
            try next.sh.spawn(case.source, .{ .deterministic = seed, .answers = answers.items, .id = "replay-1" })
        else
            try next.py.spawn(case.source, .{ .deterministic = seed, .answers = answers.items, .id = "replay-1" });
        defer replay.deinit();
        try expect(try replay.next() == null);
        try expectEqualStrings(case.value, replay.state().value.?);
        try expectEqual(0, other.calls);
    }
    var buf: [16]u8 = undefined;
    try expectEqualStrings("after\n", readBack(&box, "/work/log", &buf));
}

test "lazy files: a synchronous Node read waits on its backend and replays without it" {
    if (!config.node) return error.SkipZigTest;
    var repo: Memory = .{};
    defer repo.deinit();
    try repo.put("/a.txt", "lazy\n");
    const mounts: []const Runtime.Filesystem.Mount = &.{.{ .path = "/repo", .backend = readOnly(&repo, "A") }};
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{ .mounts = mounts }) },
        .cwd = "/repo",
    });
    defer box.deinit();
    const source =
        \\const fs = require('node:fs')
        \\fs.appendFileSync('/work/log', 'w')
        \\text(fs.readFileSync('a.txt', 'utf8'))
    ;
    // Each answer that has not landed stops the cell at the call, which waits on `fs.load`.
    repo.pending = 2;
    var cell = try box.js.spawn(source, .{});
    defer cell.deinit();
    for (0..2) |_| {
        const state = cell.state();
        try expectEqual(.waiting, state.status);
        try expectEqual(1, state.pending.len);
        try expectEqualStrings("fs.load", state.pending[0].tool);
        try expect(std.mem.indexOf(u8, state.pending[0].input, "a.txt") != null);
        try cell.resolve(.{ .id = state.pending[0].id });
    }
    try expectEqual(.ok, cell.state().status);
    try host.expectEvent(cell.state().events, 0, "lazy\n");
    var buf: [8]u8 = undefined;
    // The append before the read ran once, though the read stopped the cell twice.
    try expectEqualStrings("w", readBack(&box, "/work/log", &buf));
    // An automatic run waits on the same loads, and a deterministic one replays them from
    // its answers on a backend that never answers.
    repo.pending = 2;
    try host.expectRun(box.js, "text(require('node:fs').readFileSync('a.txt', 'utf8'))", "lazy\n");
    const seed: sdk.Deterministic = .{ .seed = 5, .started_at = 0 };
    repo.pending = 2;
    var recorded = try box.js.spawn(source, .{ .deterministic = seed, .id = "turn-1" });
    defer recorded.deinit();
    try expect(try recorded.next() == null);
    var answers = recorded.takeAnswers();
    defer answers.deinit();
    var other: Memory = .{};
    defer other.deinit();
    other.pending = std.math.maxInt(u32);
    const silent: []const Runtime.Filesystem.Mount = &.{.{ .path = "/repo", .backend = readOnly(&other, "A") }};
    var next = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.fs(.{ .mounts = silent }) },
        .cwd = "/repo",
    });
    defer next.deinit();
    var replay = try next.js.spawn(source, .{ .deterministic = seed, .answers = answers.items, .id = "turn-1" });
    defer replay.deinit();
    try expectEqual(.ok, replay.state().status);
    try expectEqual(0, other.calls);
}

test "lazy files: exec waits on an unloaded file and repeats no write" {
    var repo: Memory = .{};
    defer repo.deinit();
    try repo.put("/a.txt", "lazy\n");
    try repo.put("/b.txt", "nested\n");
    try repo.put("/c.txt", "manual\n");
    const mounts: []const Runtime.Filesystem.Mount = &.{.{ .path = "/repo", .backend = readOnly(&repo, "A") }};
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.sh(), sdk.python(), sdk.fs(.{ .mounts = mounts }) },
        .cwd = "/repo",
    });
    defer box.deinit();
    // Each pass after a load runs the script again from its start. A write before the read
    // lands once, since the second pass takes it from the journal.
    repo.pending = 3;
    var sh = try box.sh.exec("echo before >> /work/log; cat a.txt; nosuch; echo $? >> /work/log");
    defer sh.deinit();
    try expectEqual(0, sh.exit_code);
    try expectEqualStrings("lazy\n", sh.stdout);
    try expectEqualStrings("sh: line 1: nosuch: command not found\n", sh.stderr);
    try expectEqual(0, repo.pending);
    var buf: [32]u8 = undefined;
    try expectEqualStrings("before\n127\n", readBack(&box, "/work/log", &buf));
    repo.pending = 2;
    var py = try box.py.exec(
        \\open('/work/py', 'a').write('x')
        \\print(open('a.txt').read() + input(), end='')
    , .{ .stdin = "!" });
    defer py.deinit();
    try expectEqual(0, py.exit_code);
    try expectEqualStrings("lazy\n!", py.stdout);
    try expectEqual(0, repo.pending);
    try expectEqualStrings("x", readBack(&box, "/work/py", &buf));
    // A guest's `tools.py.exec` in an automatic run waits too, and its write lands once.
    repo.pending = 2;
    var run = try box.js.exec(
        \\const r = await tools.py.exec("open('/work/js', 'a').write('y')\nprint(open('b.txt').read(), end='')")
        \\text(r.stdout)
    , .{});
    defer run.deinit();
    try expectEqualStrings("nested\n", run.output[0].text);
    try expectEqual(0, repo.pending);
    try expectEqualStrings("y", readBack(&box, "/work/js", &buf));
    // So does its `tools.sh.exec`, which runs as `sh.exec` does.
    try repo.put("/d.txt", "shell\n");
    repo.pending = 2;
    var shell = try box.js.exec(
        \\const r = await tools.sh.exec('echo z >> /work/sh; cat d.txt; nosuch')
        \\text(r.stdout + r.exitCode)
    , .{});
    defer shell.deinit();
    try expectEqualStrings("shell\n127", shell.output[0].text);
    try expectEqual(0, repo.pending);
    try expectEqualStrings("z\n", readBack(&box, "/work/sh", &buf));
    // A nested script out of fuel rejects its call with `Limit`, as one without lazy mounts
    // does, and the cell keeps the half of its fuel the script could not borrow.
    var spent = try box.js.exec(
        \\try { await tools.py.exec('while True: pass') } catch (e) { text(e.message) }
    , .{ .limits = .{ .fuel = 2_000_000 } });
    defer spent.deinit();
    try expectEqualStrings("Limit", spent.output[0].text);
    // A script past its pipe's eighth of 64 MiB fails with `limit`, as one without lazy
    // mounts does. `tail` keeps its last N bytes in the pipe.
    try expectError(error.Limit, box.sh.exec("yes | head -c 9000000 | tail -c 9000000 | wc -c"));
    // A manual cell's nested `tools.sh.exec` waits as a cell's own call.
    repo.pending = 2;
    var cell = try box.js.spawn("text((await tools.sh.exec('cat c.txt')).stdout)", .{});
    defer cell.deinit();
    try expect(try cell.next() == null);
    var manual = try cell.result(null);
    defer manual.deinit();
    try expectEqualStrings("manual\n", manual.output[0].text);
    try expectEqual(0, repo.pending);
}

test "lazy files: a revocation or cancellation stops a script inside its pass" {
    // Each script reads a.txt, whose backend read holds the script until the test has begun
    // its stop, then loops for many slices before it writes /work/after. A pass that never
    // checks between slices finishes the loop and writes the file.
    const Stop = enum { revoke, cancel };
    const cases = [_]struct { stop: Stop, source: []const u8 }{
        .{ .stop = .revoke, .source =
        \\await tools.sh.exec('cat a.txt; i=0; while [ $i -lt 2000000 ]; do i=$((i+1)); done; echo x > /work/after')
        },
        .{ .stop = .cancel, .source =
        \\await tools.sh.exec('cat a.txt; i=0; while [ $i -lt 2000000 ]; do i=$((i+1)); done; echo x > /work/after')
        },
        .{ .stop = .revoke, .source =
        \\await tools.py.exec("open('a.txt').read()\nfor i in range(3000000): pass\nopen('/work/after', 'w').write('x')")
        },
    };
    for (cases) |case| {
        var repo: Memory = .{};
        defer repo.deinit();
        try repo.put("/a.txt", "go\n");
        var opened: std.Io.Event = .unset;
        var proceed: std.Io.Event = .unset;
        repo.opened = &opened;
        repo.proceed = &proceed;
        const mounts: []const Runtime.Filesystem.Mount = &.{.{ .path = "/repo", .backend = readOnly(&repo, "A") }};
        var box = try Runtime.create(gpa, io, .{
            .limits = .{ .fuel = 10_000_000_000 },
            .tools = &.{ sdk.javascript(.{}), sdk.sh(), sdk.python(), sdk.fs(.{ .mounts = mounts }) },
            .cwd = "/repo",
        });
        defer box.deinit();
        const view = try box.scope(.{});
        var active = try io.concurrent(Runtime.Scoped.exec, .{ view.js, case.source, .{} });
        defer if (active.cancel(io)) |run| {
            var owned = run;
            owned.deinit();
        } else |_| {};
        try opened.waitTimeout(io, host.timeout);
        proceed.set(io);
        switch (case.stop) {
            .revoke => {
                view.revoke();
                try expectError(error.Canceled, active.await(io));
            },
            .cancel => try expectError(error.Canceled, active.cancel(io)),
        }
        var buf: [8]u8 = undefined;
        try expectEqualStrings("NotFound", readBack(&box, "/work/after", &buf));
    }
}

test "apply: merges a Hand's edits against its base, all or none" {
    var repo: Memory = .{};
    defer repo.deinit();
    try repo.put("/main", "A");
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mounts: []const Runtime.Filesystem.Mount = &.{.{ .path = "/repo", .backend = readOnly(&repo, "A") }};
    var brain = try Runtime.create(gpa, io, .{ .tools = &.{sdk.fs(.{ .mounts = mounts })}, .cwd = "/repo" });
    defer brain.deinit();
    var hand = try Runtime.create(gpa, io, .{ .tools = &.{sdk.fs(.{ .mounts = mounts })}, .cwd = "/repo" });
    defer hand.deinit();
    _ = try brain.fs.writeFile(.{ .path = "main", .data = "brain-v1" });
    _ = try brain.fs.writeFile(.{ .path = "new", .data = "new" });
    const outgoing = try brain.fs.changes(arena, "/repo");
    const start = try hand.fs.changes(arena, "/repo");
    try expectEqual(.committed, (try hand.fs.apply(arena, "/repo", .{ .changes = outgoing, .base = start })).status);
    // The Brain edits again while the Hand removes one file and adds another.
    _ = try brain.fs.writeFile(.{ .path = "main", .data = "brain-v2" });
    try hand.fs.rm(.{ .path = "new" });
    _ = try hand.fs.writeFile(.{ .path = "result", .data = "passed" });
    const incoming = try hand.fs.changes(arena, "/repo");
    const applied = try brain.fs.apply(arena, "/repo", .{ .changes = incoming, .base = outgoing });
    try expectEqual(.committed, applied.status);
    try expectEqual(2, applied.paths.len);
    try expectEqualStrings("/new", applied.paths[0]);
    try expectEqualStrings("/result", applied.paths[1]);
    var buf: [32]u8 = undefined;
    try expectEqualStrings("brain-v2", readBack(&brain, "main", &buf));
    try expectEqualStrings("NotFound", readBack(&brain, "new", &buf));
    try expectEqualStrings("passed", readBack(&brain, "result", &buf));
    // Both sides changed main: a conflict that writes nothing, not even the Hand's other file.
    _ = try hand.fs.writeFile(.{ .path = "main", .data = "hand" });
    _ = try hand.fs.writeFile(.{ .path = "extra", .data = "x" });
    const clash = try brain.fs.apply(arena, "/repo", .{ .changes = try hand.fs.changes(arena, "/repo"), .base = outgoing });
    try expectEqual(.conflict, clash.status);
    try expectEqual(1, clash.paths.len);
    try expectEqualStrings("/main", clash.paths[0]);
    try expectEqualStrings("NotFound", readBack(&brain, "extra", &buf));
    try expectEqualStrings("brain-v2", readBack(&brain, "main", &buf));
    // A base from another backend revision conflicts before any path is compared.
    var moved = outgoing;
    moved.version = "B";
    const stale = try brain.fs.apply(arena, "/repo", .{ .changes = incoming, .base = moved });
    try expectEqual(.conflict, stale.status);
    try expectEqual(0, stale.paths.len);
    try expectEqualStrings("A", stale.version.?);
}

test "apply: a store commits every file in one head swap" {
    var repo: Memory = .{};
    defer repo.deinit();
    try repo.put("/a", "old");
    try repo.put("/b", "old");
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mounts: []const Runtime.Filesystem.Mount = &.{.{ .path = "/repo", .backend = readOnly(&repo, "A") }};
    var memory = try sdk.stores.memory(gpa, io);
    defer memory.deinit();
    var gate: Gate = .{ .inner = &memory };
    var gated = gate.store();
    const edits: Runtime.Files.Changes = .{
        .version = "A",
        .files = &.{ .{ .path = "/a", .data = "new" }, .{ .path = "/b", .data = "new" } },
    };
    {
        var box = try Runtime.create(gpa, io, .{ .store = &gated, .tools = &.{sdk.fs(.{ .mounts = mounts })} });
        defer box.deinit();
        const base = try box.fs.changes(arena, "/repo");
        // Refuse every swap after the next one, as a crash after one commit would.
        gate.allowed = gate.swaps + 1;
        try expectEqual(.committed, (try box.fs.apply(arena, "/repo", .{ .changes = edits, .base = base })).status);
        try expectEqual(gate.allowed, gate.swaps);
        // With no swap left, a second apply fails and fences the owner. The store keeps
        // both files as the first apply left them.
        const second: Runtime.Files.Changes = .{
            .version = "A",
            .files = &.{ .{ .path = "/a", .data = "third" }, .{ .path = "/b", .data = "third" } },
        };
        try expectError(error.Storage, box.fs.apply(arena, "/repo", .{ .changes = second, .base = edits }));
    }
    var next = try Runtime.restore(gpa, io, .{ .store = &memory, .tools = &.{sdk.fs(.{ .mounts = mounts })} });
    defer next.deinit();
    var buf: [16]u8 = undefined;
    try expectEqualStrings("new", readBack(&next, "/repo/a", &buf));
    try expectEqualStrings("new", readBack(&next, "/repo/b", &buf));
}

test "mounts: read a path through a chain of directory links" {
    // Each hop's path has the same length, so a stat kept by address would answer the next hop.
    var repo: Memory = .{};
    defer repo.deinit();
    try repo.put("/p3", Memory.directory);
    try repo.put("/p3/x", "found\n");
    try repo.put("/p2", "p3");
    try repo.put("/p1", "p2");
    try repo.links.put(gpa, "/p2", {});
    try repo.links.put(gpa, "/p1", {});
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.sh(), sdk.fs(.{ .mounts = &.{.{ .path = "/m", .backend = repo.backend() }} }) },
    });
    defer box.deinit();
    var buf: [16]u8 = undefined;
    for ([_][]const u8{ "/m/p3/x", "/m/p2/x", "/m/p1/x" }) |path| {
        try expectEqualStrings("found\n", readBack(&box, path, &buf));
        try expectEqual(6, (try box.fs.stat(.{ .path = path })).size);
    }
    try expectEqualStrings("NotFound", readBack(&box, "/m/p1/y", &buf));
    var sh = try box.sh.exec("cat /m/p1/x && echo new > /m/p1/z && cat /m/p2/z");
    defer sh.deinit();
    try expectEqualStrings("found\nnew\n", sh.stdout);
}

test "mounts: keep backend modes, times and links, and rename a base directory lazily" {
    // Hand-derived: 1,700,000,000,000 ms is the backend's time for every entry.
    const time_ms = 1_700_000_000_000;
    var repo: Memory = .{ .mtime = time_ms * std.time.ns_per_ms };
    defer repo.deinit();
    try repo.put("/sql", Memory.directory);
    try repo.put("/sql/q.sql", "select 1;\n");
    try repo.put("/sql/deep", Memory.directory);
    try repo.put("/sql/deep/c.sql", "select 2;\n");
    try repo.put("/latest", "sql/q.sql");
    try repo.links.put(gpa, "/latest", {});
    try repo.modes.put(gpa, "/sql", 0o750);
    try repo.modes.put(gpa, "/sql/q.sql", 0o755);
    var notes: Memory = .{};
    defer notes.deinit();
    try notes.put("/todo", "ship\n");
    const mounts: []const Runtime.Filesystem.Mount = &.{
        .{ .path = "/repo", .backend = readOnly(&repo, "A") },
        .{ .path = "/notes", .backend = notes.backend() },
    };
    var box = try Runtime.create(gpa, io, .{
        .tools = &.{ sdk.javascript(.{}), sdk.sh(), sdk.fs(.{ .mounts = mounts }) },
        .cwd = "/repo",
    });
    defer box.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var buf: [64]u8 = undefined;
    // The backend's mode, time and link show through the overlay.
    const query = try box.fs.stat(.{ .path = "sql/q.sql" });
    try expectEqual(0o100755, query.mode);
    try expectEqual(time_ms, query.mtime_ms);
    try expectEqual(0o040750, (try box.fs.stat(.{ .path = "sql" })).mode);
    try expectEqual(0o120777, (try box.fs.lstat(.{ .path = "latest" })).mode);
    try expectEqualStrings("sql/q.sql", try box.fs.readlink(.{ .path = "latest", .buffer = &buf }));
    try expectEqualStrings("select 1;\n", readBack(&box, "latest", &buf));
    // A chmod copies the file up with its time.
    try box.fs.chmod(.{ .path = "sql/q.sql", .mode = 0o600 });
    const changed = try box.fs.stat(.{ .path = "sql/q.sql" });
    try expectEqual(0o100600, changed.mode);
    try expectEqual(time_ms, changed.mtime_ms);
    // Renaming the base directory loads none of its files, and a read loads only its own.
    repo.reads = 0;
    try box.fs.rename(.{ .path = "sql", .dest = "queries" });
    try expectEqual(0, repo.reads);
    try expectEqualStrings("select 2;\n", readBack(&box, "queries/deep/c.sql", &buf));
    try expectEqual(1, repo.reads);
    try expectEqualStrings("NotFound", readBack(&box, "sql/deep/c.sql", &buf));
    try expectEqual(0o040750, (try box.fs.stat(.{ .path = "queries" })).mode);
    try expectEqual(0o100600, (try box.fs.stat(.{ .path = "queries/q.sql" })).mode);
    try expectEqualStrings("NotFound", readBack(&box, "latest", &buf));
    // A link may lead into another mount. A rename across mounts and a mount point's mode
    // still refuse.
    try box.fs.symlink(.{ .target = "/notes/todo", .path = "todo" });
    try expectEqualStrings("ship\n", readBack(&box, "todo", &buf));
    try expectError(error.CrossDevice, box.fs.rename(.{ .path = "queries", .dest = "/notes/q" }));
    try expectError(error.CrossDevice, box.fs.rename(.{ .path = "queries/q.sql", .dest = "/work/q" }));
    try expectError(error.Busy, box.fs.chmod(.{ .path = "/repo", .mode = 0o700 }));
    // The shell moves a directory that shows the backend's, as `mv` within one mount does.
    var sh = try box.sh.exec(
        \\mv queries/deep queries/inner && chmod 755 queries/inner/c.sql &&
        \\ln -s inner/c.sql queries/c-link && cat queries/c-link && readlink queries/c-link
    );
    defer sh.deinit();
    try expectEqualStrings("", sh.stderr);
    try expectEqualStrings("select 2;\ninner/c.sql\n", sh.stdout);
    // Node fs makes the same calls on the Node image, and guest tools.fs on the others.
    const calls = if (config.node)
        \\const fs = require('node:fs')
        \\fs.chmodSync('queries/inner/c.sql', 0o700)
        \\fs.renameSync('queries/inner', 'queries/deeper')
        \\fs.symlinkSync('/notes/todo', 'todo2')
        \\try { fs.renameSync('queries', '/notes/queries') } catch (e) { out.push(e.code) }
        \\out.push((fs.statSync('queries/deeper/c.sql').mode & 0o7777).toString(8))
        \\out.push(fs.readFileSync('todo2', 'utf8'))
        \\
    else
        \\await tools.fs.chmod('queries/inner/c.sql', 0o700)
        \\await tools.fs.rename('queries/inner', 'queries/deeper')
        \\await tools.fs.symlink('/notes/todo', 'todo2')
        \\try { await tools.fs.rename('queries', '/notes/queries') } catch (e) { out.push(e.code) }
        \\out.push(((await tools.fs.stat('queries/deeper/c.sql')).mode & 0o7777).toString(8))
        \\out.push(await tools.fs.readFile('todo2', 'utf8'))
        \\
    ;
    try host.expectRun(box.js, "const out = []\n" ++ calls ++ "text(JSON.stringify(out))",
        \\["EXDEV","700","ship\n"]
    );
    // The edits name each move from the backend's path, each link and each mode.
    const edits = try box.fs.changes(arena, "/repo");
    try expectEqual(2, edits.files.len);
    try expectEqualStrings("/queries/deeper/c.sql", edits.files[0].path);
    try expectEqualStrings("select 2;\n", edits.files[0].data);
    try expectEqual(0o700, edits.files[0].mode);
    try expectEqualStrings("/queries/q.sql", edits.files[1].path);
    try expectEqual(0o600, edits.files[1].mode);
    try expectEqual(0, edits.directories.len);
    try expectEqual(0, edits.modes.len);
    try expectEqual(2, edits.deleted.len);
    try expectEqualStrings("/queries/deep", edits.deleted[0]);
    try expectEqualStrings("/sql", edits.deleted[1]);
    try expectEqual(3, edits.links.len);
    try expectEqualStrings("/queries/c-link", edits.links[0].path);
    try expectEqualStrings("inner/c.sql", edits.links[0].target);
    try expectEqualStrings("/todo2", edits.links[2].path);
    try expectEqualStrings("/notes/todo", edits.links[2].target);
    try expectEqual(2, edits.moved.len);
    try expectEqualStrings("/sql", edits.moved[0].from);
    try expectEqualStrings("/queries", edits.moved[0].to);
    try expectEqualStrings("/sql/deep", edits.moved[1].from);
    try expectEqualStrings("/queries/deeper", edits.moved[1].to);
    // A Hand on the same backend applies them and shows the same tree without loading it.
    var hand = try Runtime.create(gpa, io, .{ .tools = &.{sdk.fs(.{ .mounts = mounts })}, .cwd = "/repo" });
    defer hand.deinit();
    const start = try hand.fs.changes(arena, "/repo");
    repo.reads = 0;
    const applied = try hand.fs.apply(arena, "/repo", .{ .changes = edits, .base = start });
    try expectEqual(.committed, applied.status);
    try expectEqual(0, repo.reads);
    try expectEqualStrings("select 1;\n", readBack(&hand, "queries/q.sql", &buf));
    try expectEqual(0o100700, (try hand.fs.stat(.{ .path = "queries/deeper/c.sql" })).mode);
    try expectEqual(0o040750, (try hand.fs.stat(.{ .path = "queries" })).mode);
    try expectEqualStrings("NotFound", readBack(&hand, "queries/deep", &buf));
    try expectEqualStrings("NotFound", readBack(&hand, "sql", &buf));
    try expectEqualStrings("/notes/todo", try hand.fs.readlink(.{ .path = "todo", .buffer = &buf }));
    const mirrored = try hand.fs.changes(arena, "/repo");
    try expectEqual(edits.moved.len, mirrored.moved.len);
    try expectEqual(edits.links.len, mirrored.links.len);
    try expectEqual(edits.deleted.len, mirrored.deleted.len);
    try expectEqual(edits.files.len, mirrored.files.len);
    try expectEqualStrings(edits.moved[1].to, mirrored.moved[1].to);
}

test "mounts: a directory moved below a deletion still shows the backend's files" {
    var repo: Memory = .{};
    defer repo.deinit();
    try repo.put("/old", Memory.directory);
    try repo.put("/old/stale", "x");
    try repo.put("/src", Memory.directory);
    try repo.put("/src/a", "A");
    try repo.put("/src/b", "B");
    const mounts: []const Runtime.Filesystem.Mount = &.{.{ .path = "/repo", .backend = readOnly(&repo, "A") }};
    var box = try Runtime.create(gpa, io, .{ .tools = &.{sdk.fs(.{ .mounts = mounts })}, .cwd = "/repo" });
    defer box.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The deletion of /old hides the backend's /old, but not the /src it now holds.
    try box.fs.rm(.{ .path = "old", .recursive = true });
    try box.fs.mkdir(.{ .path = "old" });
    try box.fs.rename(.{ .path = "src", .dest = "old/src" });
    var buf: [32]u8 = undefined;
    try expectEqualStrings("A", readBack(&box, "old/src/a", &buf));
    try expectEqualStrings("NotFound", readBack(&box, "old/stale", &buf));
    // A deletion below the moved directory hides only its own path.
    try box.fs.rm(.{ .path = "old/src/b" });
    try expectEqualStrings("NotFound", readBack(&box, "old/src/b", &buf));
    var names = try box.fs.readdir(.{ .path = "old", .buffer = &buf });
    try expectEqualStrings("src", names.next().?);
    try expectEqual(null, names.next());
    const edits = try box.fs.changes(arena, "/repo");
    try expectEqual(1, edits.directories.len);
    try expectEqualStrings("/old", edits.directories[0]);
    try expectEqual(3, edits.deleted.len);
    try expectEqualStrings("/old", edits.deleted[0]);
    try expectEqualStrings("/old/src/b", edits.deleted[1]);
    try expectEqualStrings("/src", edits.deleted[2]);
    try expectEqual(1, edits.moved.len);
    try expectEqualStrings("/src", edits.moved[0].from);
    try expectEqualStrings("/old/src", edits.moved[0].to);
    // A Hand applies the deletion, the move and the directory in the order `Changes` names.
    var hand = try Runtime.create(gpa, io, .{ .tools = &.{sdk.fs(.{ .mounts = mounts })}, .cwd = "/repo" });
    defer hand.deinit();
    const start = try hand.fs.changes(arena, "/repo");
    try expectEqual(.committed, (try hand.fs.apply(arena, "/repo", .{ .changes = edits, .base = start })).status);
    try expectEqualStrings("A", readBack(&hand, "old/src/a", &buf));
    try expectEqualStrings("NotFound", readBack(&hand, "old/src/b", &buf));
    try expectEqualStrings("NotFound", readBack(&hand, "old/stale", &buf));
    try expectEqualStrings("NotFound", readBack(&hand, "src/a", &buf));
}
