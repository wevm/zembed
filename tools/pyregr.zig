//! Runs CPython's regression tests on Zembed's Python and scores them against RustPython's:
//! `zig build test:python:regrtest -Dpyregr-lib=PATH`.
//!
//! PATH is RustPython's `Lib` at the commit `oracle.lock` pins, CPython 3.15's standard library
//! with its tests. `tests/python/regrtest/rustpython-passing.txt` lists every test id that
//! RustPython built at that commit passes, as its nightly `extra_tests/jsontests.py` run
//! reports, and `modules.txt` lists the test modules in its order. Each module runs in a fresh
//! machine in a child process, whose files are the host's: `Lib` reads in place, and writes go
//! to the worker's scratch directory, its working directory. The runner loads the module with
//! `unittest` and prints one line per test.
//!
//! The score counts the RustPython-passing tests that pass here. `expected-failures.txt` lists
//! the rest. The run fails when a listed test passes or an unlisted one fails, and `--update`
//! rewrites the list and `score.md`. `left-out.txt` names the modules that neither run nor
//! count, each with its reason.
//!
//! `--engine PROGRAM` runs each module on the machine of another program, which asks this one's
//! host over its standard streams (`serveEngine`). The modules, limits, files, clocks and lists stay
//! the same. `--out DIR` keeps each module's lines, so two engines compare test by test.
//!
//! pyregr ROOT LIB [--update] [--only PREFIX,...] [--jobs N] [--shard K/N] [--engine PROGRAM] [--out DIR]
//! pyregr --module ROOT LIB NAME OUT [PROGRAM]
const std = @import("std");
const assert = std.debug.assert;
const python = @import("python");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// Each module's heap, mark stack and fuel. CPython's suite allocates freely. Fuel ends a
/// module at the same instruction on every machine, so the ratchet does not depend on speed.
/// test_pickle used between 2,990,000,000 and 3,000,000,000, so the cap leaves it a third more.
const heap_bytes = 1 << 30;
const mark_slots = 1 << 20;
const module_fuel = 4_000_000_000;
/// Fuel between writes of a module's output.
const slice_fuel = 200_000_000;
/// A module still running after this is killed, and none of its tests pass, since how far it
/// got depends on the machine. It guards against natives that spin without spending fuel.
const module_timeout_ms = 600_000;
/// How often the parent checks its children.
const poll_ms = 100;

const runner =
    \\import sys
    \\lib, name = sys.argv[1], sys.argv[2]
    \\sys.path[:0] = [lib]
    \\import os
    \\# The host lets a module write only under its working directory, as regrtest's temp cwd.
    \\os.environ.setdefault("TMPDIR", os.getcwd())
    \\import gc, unittest
    \\_native = gc._native
    \\def say(kind, test, err=None):
    \\    _native.fuel_alarm(0, None)
    \\    tid = test.id() if hasattr(test, "id") else str(test)
    \\    why = ""
    \\    if err is not None:
    \\        try:
    \\            why = "\t%s: %s" % (type(err[1]).__name__, err[1])
    \\        except BaseException:
    \\            why = "\t%s" % type(err[1]).__name__
    \\    why = why.replace("\n", " ").replace("\x1e", " ")
    \\    if len(why) > 320: why = why[:100] + " ... " + why[-200:]
    \\    # A test may leave its output without a newline, as the verbose timings do, so each
    \\    # marker starts its own line.
    \\    sys.__stdout__.write("\n\x1e%s %s%s\n" % (kind, tid, why))
    \\# A test that runs past its fuel fails with this, and the module goes on to the next test.
    \\class TestFuelExceeded(BaseException): pass
    \\def ring(): raise TestFuelExceeded("the test ran past %d units of fuel" % test_fuel)
    \\test_fuel = 600_000_000
    \\class Result(unittest.TestResult):
    \\    def startTest(self, test):
    \\        super().startTest(test)
    \\        self.failfast = False
    \\        _native.fuel_alarm(test_fuel, ring, 5_000_000)
    \\    def stopTest(self, test):
    \\        _native.fuel_alarm(0, None)
    \\        super().stopTest(test)
    \\    def addSuccess(self, test): say("PASS", test)
    \\    def addFailure(self, test, err): say("FAIL", test, err)
    \\    def addError(self, test, err): say("ERROR", test, err)
    \\    def addSkip(self, test, reason): say("SKIP", test)
    \\    def addExpectedFailure(self, test, err): say("XFAIL", test)
    \\    def addUnexpectedSuccess(self, test): say("XPASS", test)
    \\    # A subtest catches the fuel alarm's exception, and `say` stops the alarm, so `failfast`
    \\    # makes `subTest` end the test with `_ShouldStop` instead of going on without a bound.
    \\    def addSubTest(self, test, subtest, err):
    \\        if err is None: return
    \\        say("FAIL", test, err)
    \\        if isinstance(err[1], TestFuelExceeded): self.failfast = True
    \\def load(name):
    \\    suite = unittest.defaultTestLoader.loadTestsFromName("test." + name)
    \\    # A package with no `load_tests` runs the test modules under it, as regrtest's
    \\    # `load_package_tests` does for its parent.
    \\    pkg = sys.modules.get("test." + name)
    \\    if suite.countTestCases() == 0 and hasattr(pkg, "__path__"):
    \\        suite = unittest.defaultTestLoader.discover(pkg.__path__[0], top_level_dir=lib)
    \\    return suite
    \\# RustPython's run loads a whole package before it runs a test, so a module may rely on
    \\# what an earlier sibling imported: `importlib.metadata` brings in `importlib.abc` for
    \\# `test_importlib.resources`. Load the siblings that `discover` reaches first.
    \\if "." in name:
    \\    parent, child = name.rsplit(".", 1)
    \\    here = os.path.join(lib, "test", *parent.split("."))
    \\    for entry in sorted(os.listdir(here)):
    \\        stem = entry[:-3] if entry.endswith(".py") else entry
    \\        if stem == child: break
    \\        package = os.path.isfile(os.path.join(here, entry, "__init__.py"))
    \\        if not package and not (entry.startswith("test") and entry.endswith(".py")): continue
    \\        try: load(parent + "." + stem)
    \\        except BaseException: pass
    \\try:
    \\    suite = load(name)
    \\except unittest.SkipTest:
    \\    sys.__stdout__.write("\x1eMODULE-SKIP %s\n" % name)
    \\    raise SystemExit(0)
    \\suite.run(Result())
    \\sys.__stdout__.write("\x1eDONE %s\n" % name)
;

/// The host's files: reads anywhere, writes only under `scratch`.
const Disk = struct {
    io: std.Io,
    scratch: Bytes,
    /// Clock reads so far, and the entropy stream, both fixed per module so a run repeats.
    reads: i64 = 0,
    rng: std.Random.DefaultPrng,

    fn files(d: *Disk) python.Files {
        return .{
            .context = d,
            .read = read,
            .write = write,
            .stat = stat,
            .list = list,
            .remove = remove,
            .mkdir = mkdir,
            .rename = rename,
            .utime = utime,
            .lstat = lstat,
            .chmod = chmod,
            .symlink = symlink,
            .readlink = readlink,
            .link = link,
            .read_range = readRange,
            .write_at = writeAt,
        };
    }

    fn self(context: *anyopaque) *Disk {
        return @ptrCast(@alignCast(context));
    }

    /// Paths longer than this reach the host one directory at a time, as the kernel refuses
    /// a path past PATH_MAX. Such a walk follows no symbolic link.
    const long_path = 3072;

    /// An entry as a directory handle and a name in it.
    const At = struct {
        dir: std.Io.Dir,
        sub: Bytes,
        owned: bool,

        fn close(a: At, io: std.Io) void {
            if (a.owned) a.dir.close(io);
        }
    };

    /// The directory that holds `path` and its last name. A long path opens each directory
    /// from the root without following links, so the entry stays where its text says.
    fn at(d: *Disk, path: Bytes) python.FileError!At {
        if (path.len <= long_path) return .{ .dir = std.Io.Dir.cwd(), .sub = path, .owned = false };
        assert(path[0] == '/');
        const last = std.mem.lastIndexOfScalar(u8, path, '/').?;
        var dir = std.Io.Dir.cwd().openDir(d.io, "/", .{}) catch |e| return mapErr(e);
        var it = std.mem.tokenizeScalar(u8, path[0..last], '/');
        while (it.next()) |name| {
            const next = dir.openDir(d.io, name, .{ .follow_symlinks = false }) catch |e| {
                dir.close(d.io);
                return mapErr(e);
            };
            dir.close(d.io);
            dir = next;
        }
        assert(last < path.len);
        return .{ .dir = dir, .sub = if (last + 1 == path.len) "." else path[last + 1 ..], .owned = true };
    }

    fn writable(d: *Disk, path: Bytes) python.FileError!void {
        if (!std.mem.startsWith(u8, path, d.scratch)) return error.Denied;
        // A long path's walk follows no link, so its text keeps it in the scratch.
        if (path.len > long_path) return;
        // A symbolic link or ".." in the scratch may lead anywhere, so the directory that
        // holds the entry must resolve inside the scratch too.
        const parent = std.fs.path.dirname(path) orelse return error.Denied;
        try d.inside(parent);
    }

    /// Refuses a write that follows `path`'s final link out of the scratch.
    fn writableTarget(d: *Disk, path: Bytes) python.FileError!void {
        try d.writable(path);
        if (path.len > long_path) {
            // The walk follows no link, and neither may the write at its end.
            const st = describe(d, path, false) catch |err| switch (err) {
                error.NotFound => return,
                else => return err,
            };
            if (st.link) return error.Denied;
            return;
        }
        d.inside(path) catch |err| switch (err) {
            error.NotFound => {},
            else => return err,
        };
    }

    fn inside(d: *Disk, path: Bytes) python.FileError!void {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const n = std.Io.Dir.cwd().realPathFile(d.io, path, &buf) catch |e| return mapErr(e);
        const m = std.Io.Dir.cwd().realPathFile(d.io, d.scratch, &root_buf) catch |e| return mapErr(e);
        const real = buf[0..n];
        const root = root_buf[0..m];
        if (!std.mem.startsWith(u8, real, root)) return error.Denied;
        if (real.len > root.len and real[root.len] != '/') return error.Denied;
    }

    fn mapErr(err: anyerror) python.FileError { // tidy: vtable
        return switch (err) {
            error.FileNotFound => error.NotFound,
            error.PathAlreadyExists => error.Exists,
            error.AccessDenied => error.Denied,
            error.PermissionDenied => error.NotPermitted,
            error.SymLinkLoop => error.Loop,
            error.NotSameFileSystem => error.CrossDevice,
            error.IsDir => error.IsDirectory,
            error.NotDir => error.NotDirectory,
            error.DirNotEmpty => error.NotEmpty,
            error.NoSpaceLeft => error.NoSpace,
            error.OutOfMemory => error.OutOfMemory,
            error.NameTooLong => error.NameTooLong,
            else => error.Invalid,
        };
    }

    fn read(context: *anyopaque, path: Bytes, out: *std.ArrayList(u8), gpa: Allocator) python.FileError!void {
        const d = self(context);
        const a = try d.at(path);
        defer a.close(d.io);
        const data = a.dir.readFileAlloc(d.io, a.sub, gpa, .limited(1 << 28)) catch |e| return mapErr(e);
        defer gpa.free(data);
        out.appendSlice(gpa, data) catch return error.OutOfMemory;
    }

    fn readRange(context: *anyopaque, path: Bytes, start: u64, len: u64, out: *std.ArrayList(u8), gpa: Allocator) python.FileError!void {
        const d = self(context);
        const file = std.Io.Dir.cwd().openFile(d.io, path, .{}) catch |e| return mapErr(e);
        defer file.close(d.io);
        const size = file.length(d.io) catch |e| return mapErr(e);
        const count: usize = @intCast(@min(len, size -| start));
        const used = out.items.len;
        out.resize(gpa, used + count) catch return error.OutOfMemory;
        const got = file.readPositionalAll(d.io, out.items[used..], start) catch |e| return mapErr(e);
        assert(got <= count);
        out.items.len = used + got;
    }

    fn writeAt(context: *anyopaque, path: Bytes, start: u64, data: Bytes) python.FileError!void {
        const d = self(context);
        try d.writable(path);
        const file = std.Io.Dir.cwd().openFile(d.io, path, .{ .mode = .read_write }) catch |e| return mapErr(e);
        defer file.close(d.io);
        file.writePositionalAll(d.io, data, start) catch |e| return mapErr(e);
        const now = clock(context, .realtime);
        file.setTimestamps(d.io, .{
            .access_timestamp = .{ .new = .{ .nanoseconds = now } },
            .modify_timestamp = .{ .new = .{ .nanoseconds = now } },
        }) catch |e| return mapErr(e);
    }

    fn write(context: *anyopaque, path: Bytes, data: Bytes, append: bool) python.FileError!void {
        const d = self(context);
        try d.writableTarget(path);
        const a = try d.at(path);
        defer a.close(d.io);
        const file = a.dir.createFile(d.io, a.sub, .{ .truncate = !append }) catch |e| return mapErr(e);
        defer file.close(d.io);
        if (append) {
            const end = file.length(d.io) catch |e| return mapErr(e);
            file.writePositionalAll(d.io, data, end) catch |e| return mapErr(e);
        } else {
            file.writeStreamingAll(d.io, data) catch |e| return mapErr(e);
        }
        // A write stamps the module's own clock, so `os.utime(path, None)` never moves a
        // file's time back past its write.
        const now = clock(context, .realtime);
        file.setTimestamps(d.io, .{
            .access_timestamp = .{ .new = .{ .nanoseconds = now } },
            .modify_timestamp = .{ .new = .{ .nanoseconds = now } },
        }) catch |e| return mapErr(e);
    }

    fn stat(context: *anyopaque, path: Bytes) python.FileError!python.Stat {
        return describe(self(context), path, true);
    }

    fn lstat(context: *anyopaque, path: Bytes) python.FileError!python.Stat {
        return describe(self(context), path, false);
    }

    fn describe(d: *Disk, path: Bytes, follow: bool) python.FileError!python.Stat {
        const a = try d.at(path);
        defer a.close(d.io);
        const st = a.dir.statFile(d.io, a.sub, .{ .follow_symlinks = follow }) catch |e| return mapErr(e);
        assert(follow or st.kind != .unknown);
        // The kernel stamps a change time, and an access time on a read, from the real clock,
        // which the module's own clock does not follow. A change time reads as the
        // modification time, and an access time past the module's clock reads as it too.
        const now = realtime_base + d.reads * std.time.ns_per_us;
        const atime: ?i64 = if (st.atime) |t| blk: {
            const ns: i64 = @intCast(t.nanoseconds);
            break :blk if (ns > now) null else ns;
        } else null;
        return .{
            .directory = st.kind == .directory,
            .link = st.kind == .sym_link,
            .size = st.size,
            .mtime_ns = @intCast(st.mtime.nanoseconds),
            .atime_ns = atime,
            .mode = @intCast(st.permissions.toMode() & 0o7777),
            .nlink = @intCast(st.nlink),
            .ino = @intCast(st.inode),
        };
    }

    fn chmod(context: *anyopaque, path: Bytes, mode: u32) python.FileError!void {
        const d = self(context);
        try d.writableTarget(path);
        const a = try d.at(path);
        defer a.close(d.io);
        a.dir.setFilePermissions(d.io, a.sub, .fromMode(@intCast(mode)), .{}) catch |e| return mapErr(e);
    }

    fn symlink(context: *anyopaque, target: Bytes, path: Bytes) python.FileError!void {
        const d = self(context);
        try d.writable(path);
        const a = try d.at(path);
        defer a.close(d.io);
        a.dir.symLink(d.io, target, a.sub, .{}) catch |e| return mapErr(e);
    }

    fn readlink(context: *anyopaque, path: Bytes, out: *std.ArrayList(u8), gpa: Allocator) python.FileError!void {
        const d = self(context);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const a = try d.at(path);
        defer a.close(d.io);
        const n = a.dir.readLink(d.io, a.sub, &buf) catch |e| return mapErr(e);
        assert(n <= buf.len);
        out.appendSlice(gpa, buf[0..n]) catch return error.OutOfMemory;
    }

    fn link(context: *anyopaque, from: Bytes, to: Bytes) python.FileError!void {
        const d = self(context);
        // A hard link shares the file, so its source must be a scratch file as well.
        try d.writableTarget(from);
        try d.writable(to);
        const a = try d.at(from);
        defer a.close(d.io);
        const b = try d.at(to);
        defer b.close(d.io);
        a.dir.hardLink(a.sub, b.dir, b.sub, d.io, .{}) catch |e| return mapErr(e);
    }

    fn list(context: *anyopaque, path: Bytes, out: *std.ArrayList(Bytes), gpa: Allocator) python.FileError!void {
        const d = self(context);
        const a = try d.at(path);
        defer a.close(d.io);
        var dir = a.dir.openDir(d.io, a.sub, .{ .iterate = true }) catch |e| return mapErr(e);
        defer dir.close(d.io);
        var it = dir.iterate();
        while (it.next(d.io) catch |e| return mapErr(e)) |entry| {
            const owned = gpa.dupe(u8, entry.name) catch return error.OutOfMemory;
            out.append(gpa, owned) catch {
                gpa.free(owned);
                return error.OutOfMemory;
            };
        }
    }

    fn remove(context: *anyopaque, path: Bytes, directory: bool) python.FileError!void {
        const d = self(context);
        d.writable(path) catch |err| {
            // Linux finds the entry before it checks the permission, so a missing file
            // outside the scratch reports ENOENT.
            _ = describe(d, path, false) catch |e| switch (e) {
                error.NotFound => return error.NotFound,
                else => return err,
            };
            return err;
        };
        const a = try d.at(path);
        defer a.close(d.io);
        if (directory) {
            a.dir.deleteDir(d.io, a.sub) catch |e| return mapErr(e);
        } else {
            a.dir.deleteFile(d.io, a.sub) catch |e| return mapErr(e);
        }
    }

    fn mkdir(context: *anyopaque, path: Bytes) python.FileError!void {
        const d = self(context);
        try d.writable(path);
        const a = try d.at(path);
        defer a.close(d.io);
        a.dir.createDir(d.io, a.sub, .default_dir) catch |e| return mapErr(e);
    }

    fn rename(context: *anyopaque, from: Bytes, to: Bytes) python.FileError!void {
        const d = self(context);
        try d.writable(from);
        try d.writable(to);
        const a = try d.at(from);
        defer a.close(d.io);
        const b = try d.at(to);
        defer b.close(d.io);
        std.Io.Dir.rename(a.dir, a.sub, b.dir, b.sub, d.io) catch |e| return mapErr(e);
    }

    fn utime(context: *anyopaque, path: Bytes, atime_ns: i64, mtime_ns: i64) python.FileError!void {
        const d = self(context);
        try d.writableTarget(path);
        const a = try d.at(path);
        defer a.close(d.io);
        a.dir.setTimestamps(d.io, a.sub, .{
            .access_timestamp = .{ .new = .{ .nanoseconds = atime_ns } },
            .modify_timestamp = .{ .new = .{ .nanoseconds = mtime_ns } },
        }) catch |e| return mapErr(e);
    }
};

/// The wall clock's start, 1 January 2026.
const realtime_base: i64 = 1_767_225_600 * std.time.ns_per_s;

/// The host's clocks, which `time` and `unittest`'s durations read. Every clock starts at a
/// fixed instant and advances 1 µs per read, so a module's results do not depend on the
/// machine's speed and the expected failures stay stable. `time.sleep` advances them further.
fn clock(context: *anyopaque, which: python.Clock) i64 {
    const d = Disk.self(context);
    d.reads += 1;
    const base: i64 = switch (which) {
        .realtime => realtime_base,
        .monotonic, .process, .thread => std.time.ns_per_s,
    };
    assert(d.reads > 0);
    return base + d.reads * std.time.ns_per_us;
}

/// Entropy from a stream seeded by the module's name, so a module draws the same bytes on
/// every run.
fn entropy(context: *anyopaque, out: []u8) bool {
    Disk.self(context).rng.random().bytes(out);
    return true;
}

/// Runs one test module in this process and writes its result lines to stdout.
fn runModule(io: std.Io, gpa: Allocator, lib: Bytes, name: Bytes, out_path: Bytes, engine: ?Bytes) !void {
    var scratch_buf: [256]u8 = undefined;
    const scratch = try std.fmt.bufPrint(&scratch_buf, "/tmp/zembed-pyregr/{s}", .{name});
    std.Io.Dir.cwd().deleteTree(io, scratch) catch {};
    try std.Io.Dir.cwd().createDirPath(io, scratch);
    defer std.Io.Dir.cwd().deleteTree(io, scratch) catch {};
    var disk: Disk = .{ .io = io, .scratch = scratch, .rng = .init(std.hash.Wyhash.hash(0, name)) };
    var buf: [4096]u8 = undefined;
    var file = try std.Io.Dir.cwd().createFile(io, out_path, .{});
    defer file.close(io);
    var w = file.writer(io, &buf);
    if (engine) |program| return serveEngine(io, gpa, &disk, program, &.{ "regrtest", lib, name }, &w.interface);
    // A raw allocation reserves the heap without the safe modes' fill, so a run touches
    // only the pages it uses.
    const memory_ptr = std.heap.page_allocator.rawAlloc(heap_bytes, .@"8", @returnAddress()) orelse return error.OutOfMemory;
    const memory: []align(8) u8 = @alignCast(memory_ptr[0..heap_bytes]);
    defer std.heap.page_allocator.rawFree(memory, .@"8", @returnAddress());
    const marks = try gpa.alloc(u32, mark_slots);
    defer gpa.free(marks);
    const machine = try gpa.create(python.Machine);
    defer gpa.destroy(machine);
    try machine.init(.{
        .memory = memory,
        .marks = marks,
        .gpa = gpa,
        .fuel = module_fuel,
        .files = disk.files(),
        .argv = &.{ "regrtest", lib, name },
        .cwd = scratch,
        .host = .{ .context = &disk, .clock = clock, .entropy = entropy },
    });
    defer machine.deinit();
    try machine.start(runner, "regrtest");
    // Each slice's output reaches the file, so a module the parent kills keeps its passes.
    var written: usize = 0;
    var slices: u64 = 0;
    const result = while (true) {
        const stop = machine.run(slice_fuel);
        slices += 1;
        try w.interface.writeAll(machine.stdout()[written..]);
        try w.interface.flush();
        written = machine.stdout().len;
        switch (stop) {
            .paused => {},
            .done => |r| break r,
        }
    };
    try finish(&w.interface, result, machine.stderr(), slices, machine.vm.fuel);
}

/// Writes a module's last lines: why it stopped, and its fuel.
fn finish(w: *std.Io.Writer, result: python.Result, err: Bytes, slices: u64, left: u64) !void {
    assert(slices > 0);
    assert(left <= module_fuel);
    if (result.limited) |l| {
        try w.print("\x1eMODULE-ERROR limit {t}\n", .{l});
    } else if (result.status != 0) {
        const tail = err[err.len -| 400..];
        try w.print("\x1eMODULE-ERROR status {d}\n", .{result.status});
        for (tail) |c| try w.writeByte(if (c == '\n' or c == 0x1e) ' ' else c);
        try w.writeByte('\n');
    }
    try w.print("\x1eFUEL {d}\n", .{module_fuel - left});
    // The fuel slices the module started, which bound its fuel from above.
    try w.print("\x1eSLICES {d}\n", .{slices});
    try w.flush();
}

/// What another engine sends: the operations of `python.Files` and `python.Host` in the order of
/// `AskOp` in blood/python/ask.blood, then a slice's output and the end of the run.
const Request = enum(u8) { read, read_range, write, write_at, stat, lstat, list, remove, mkdir, rename, utime, chmod, chown, symlink, readlink, link, clock, entropy, tool, output, done };

/// The errors of a reply by their position here, counted from 1. 0 is success.
const file_errors = [_]python.FileError{ error.NotFound, error.Exists, error.Denied, error.IsDirectory, error.NotDirectory, error.NotEmpty, error.NoSpace, error.OutOfMemory, error.Invalid, error.NotPermitted, error.Loop, error.CrossDevice, error.NameTooLong };

/// The two ends of another engine's standard streams. Integers are little-endian, and a text is
/// its length in 32 bits and its bytes.
const Wire = struct {
    in: *std.Io.Reader,
    out: *std.Io.Writer,

    fn text(w: Wire, arena: Allocator) !Bytes {
        const bytes = try arena.alloc(u8, try w.in.takeInt(u32, .little));
        try w.in.readSliceAll(bytes);
        return bytes;
    }

    fn sendText(w: Wire, bytes: Bytes) !void {
        try w.out.writeInt(u32, @intCast(bytes.len), .little);
        try w.out.writeAll(bytes);
    }

    fn sendStat(w: Wire, st: python.Stat) !void {
        try w.out.writeAll(&.{ @intFromBool(st.directory), @intFromBool(st.link), @intFromBool(st.atime_ns != null) });
        for ([_]u64{ st.size, @bitCast(st.mtime_ns), @bitCast(st.atime_ns orelse 0), st.ino }) |n| try w.out.writeInt(u64, n, .little);
        for ([_]u32{ st.mode, st.nlink }) |n| try w.out.writeInt(u32, n, .little);
    }
};

/// Runs the module on `program`'s machine and answers what it asks from `d`, until it ends.
fn serveEngine(io: std.Io, gpa: Allocator, d: *Disk, program: Bytes, argv: []const Bytes, w: *std.Io.Writer) !void {
    var child = try std.process.spawn(io, .{ .argv = &.{ program, "--python" }, .stdin = .pipe, .stdout = .pipe });
    var in_buf: [1 << 16]u8 = undefined;
    var out_buf: [1 << 16]u8 = undefined;
    var in = child.stdout.?.reader(io, &in_buf);
    var out = child.stdin.?.writer(io, &out_buf);
    const wire: Wire = .{ .in = &in.interface, .out = &out.interface };
    for ([_]u64{ heap_bytes, mark_slots, module_fuel, slice_fuel }) |n| try wire.out.writeInt(u64, n, .little);
    for ([_]Bytes{ runner, "regrtest", d.scratch }) |t| try wire.sendText(t);
    try wire.out.writeInt(u32, @intCast(argv.len), .little);
    for (argv) |arg| try wire.sendText(arg);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var slices: u64 = 0;
    while (true) {
        try wire.out.flush();
        _ = arena.reset(.retain_capacity);
        const request = try wire.in.takeEnum(Request, .little);
        const path = try wire.text(arena.allocator());
        const data = try wire.text(arena.allocator());
        const a = try wire.in.takeInt(i64, .little);
        const b = try wire.in.takeInt(i64, .little);
        switch (request) {
            .output => {
                slices += 1;
                try w.writeAll(data);
                try w.flush();
            },
            .done => {
                const limited: ?python.Limit = if (path.len == 0) null else std.meta.stringToEnum(python.Limit, path).?;
                try finish(w, .{ .status = @intCast(a), .limited = limited }, data, slices, @intCast(b));
                _ = try child.wait(io);
                return;
            },
            else => answer(d, wire, arena.allocator(), request, path, data, a, b) catch |err| {
                const at = for (file_errors, 1..) |e, i| {
                    if (e == err) break i;
                } else return err;
                try wire.out.writeByte(@intCast(at));
            },
        }
    }
}

/// Answers one operation: 0 and its result, or the error it fails with, before a byte is sent.
fn answer(d: *Disk, wire: Wire, arena: Allocator, request: Request, path: Bytes, data: Bytes, a: i64, b: i64) !void {
    var bytes: std.ArrayList(u8) = .empty;
    var names: std.ArrayList(Bytes) = .empty;
    const f = d.files();
    switch (request) {
        .read => try f.read(d, path, &bytes, arena),
        .read_range => try f.read_range.?(d, path, @intCast(a), @intCast(b), &bytes, arena),
        .write => try f.write(d, path, data, a == 1),
        .write_at => try f.write_at.?(d, path, @intCast(a), data),
        .stat, .lstat => {
            const st = try if (request == .stat) f.stat(d, path) else f.lstat.?(d, path);
            try wire.out.writeByte(0);
            return wire.sendStat(st);
        },
        .list => {
            try f.list(d, path, &names, arena);
            try wire.out.writeByte(0);
            try wire.out.writeInt(u32, @intCast(names.items.len), .little);
            for (names.items) |name| try wire.sendText(name);
            return;
        },
        .remove => try f.remove(d, path, a == 1),
        .mkdir => try f.mkdir(d, path),
        .rename => try f.rename(d, path, data),
        .utime => try f.utime.?(d, path, a, b),
        .chmod => try f.chmod.?(d, path, @intCast(a)),
        .symlink => try f.symlink.?(d, data, path),
        .readlink => try f.readlink.?(d, path, &bytes, arena),
        .link => try f.link.?(d, path, data),
        .clock => {
            try wire.out.writeByte(0);
            return wire.out.writeInt(i64, clock(d, @fromBackingInt(@intCast(a))), .little);
        },
        .entropy => {
            try bytes.resize(arena, @intCast(a));
            assert(entropy(d, bytes.items));
        },
        // The host serves neither, so the engine never asks.
        .chown, .tool, .output, .done => unreachable,
    }
    try wire.out.writeByte(0);
    try wire.sendText(bytes.items);
}

const Outcome = struct { passed: std.StringHashMapUnmanaged(void) = .empty, errors: std.ArrayList(Bytes) = .empty };

/// The modules `left-out.txt` names: the first word of each line, before its reason.
fn leftOut(io: std.Io, arena: Allocator, root: Bytes) !std.StringHashMapUnmanaged(void) {
    var set: std.StringHashMapUnmanaged(void) = .empty;
    for (try readLines(io, arena, try std.fs.path.join(arena, &.{ root, "left-out.txt" }))) |l| {
        const end = std.mem.indexOfAny(u8, l, " \t") orelse l.len;
        assert(end > 0);
        try set.put(arena, l[0..end], {});
    }
    assert(set.count() <= 1 << 16);
    return set;
}

/// The ids of `ids` whose module `left_out` does not name.
fn without(arena: Allocator, ids: []const Bytes, left_out: *const std.StringHashMapUnmanaged(void), known: *const std.StringHashMapUnmanaged(void)) ![]const Bytes {
    var kept: std.ArrayList(Bytes) = .empty;
    for (ids) |id| if (!left_out.contains(moduleOf(id, known))) try kept.append(arena, id);
    assert(kept.items.len <= ids.len);
    return kept.items;
}

fn readLines(io: std.Io, arena: Allocator, path: Bytes) ![]const Bytes {
    const data = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 26)) catch |e| switch (e) {
        error.FileNotFound => return &.{},
        else => return e,
    };
    var lines: std.ArrayList(Bytes) = .empty;
    var it = std.mem.tokenizeScalar(u8, data, '\n');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \r");
        if (t.len == 0 or t[0] == '#') continue;
        try lines.append(arena, t);
    }
    return lines.items;
}

/// A module's child process and the file it writes its lines to.
const Running = struct { pid: std.posix.pid_t, name: Bytes, out: Bytes, ticks: u32 = 0 };

/// This program, the directories of the lists and of `Lib`, another engine's program, and where
/// the modules' lines stay.
const Where = struct { self: Bytes, root: Bytes, lib: Bytes, engine: ?Bytes, out: ?Bytes };

/// Runs `names` in child processes, `jobs` at a time, and gathers each module's passes. The
/// parent polls every child, so a slow module holds only its own slot, and a module still
/// running after `module_timeout_ms` is killed.
fn runAll(io: std.Io, arena: Allocator, where: Where, names: []const Bytes, jobs: u32, out: *Outcome) !void {
    // Each run owns its output directory, so two runs on one machine keep their results.
    const work = where.out orelse try arena.print("/tmp/zembed-pyregr-out-{d}", .{std.c.getpid()});
    std.Io.Dir.cwd().deleteTree(io, work) catch {};
    try std.Io.Dir.cwd().createDirPath(io, work);
    defer if (where.out == null) std.Io.Dir.cwd().deleteTree(io, work) catch {};
    var next: usize = 0;
    var running: std.ArrayList(Running) = .empty;
    while (next < names.len or running.items.len > 0) {
        while (running.items.len < jobs and next < names.len) : (next += 1) {
            const file = try arena.print("{s}/{s}", .{ work, names[next] });
            const child = try std.process.spawn(io, .{
                .argv = if (where.engine) |e| &.{ where.self, "--module", where.root, where.lib, names[next], file, e } else &.{ where.self, "--module", where.root, where.lib, names[next], file },
                .stdout = .ignore,
                .stderr = .ignore,
                .pgid = 0,
            });
            try running.append(arena, .{ .pid = child.id.?, .name = names[next], .out = file });
        }
        try io.sleep(.fromMilliseconds(poll_ms), .awake);
        var i: usize = 0;
        while (i < running.items.len) {
            const r = &running.items[i];
            var status: c_int = 0;
            r.ticks += 1;
            if (std.c.waitpid(r.pid, &status, 1) != r.pid) {
                if (r.ticks * poll_ms < module_timeout_ms) {
                    i += 1;
                    continue;
                }
                std.posix.kill(-r.pid, .KILL) catch {};
                _ = std.c.waitpid(r.pid, &status, 0);
                try out.errors.append(arena, try arena.print("{s}: timed out", .{r.name}));
                std.debug.print("{s} timed out\n", .{r.name});
                _ = running.swapRemove(i);
                continue;
            }
            try collect(io, arena, r.*, out);
            _ = running.swapRemove(i);
        }
    }
}

/// Reads a finished module's lines.
fn collect(io: std.Io, arena: Allocator, r: Running, out: *Outcome) !void {
    const text = std.Io.Dir.cwd().readFileAlloc(io, r.out, arena, .limited(1 << 26)) catch "";
    var done = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len < 2 or line[0] != 0x1e) continue;
        const body = line[1..];
        if (std.mem.startsWith(u8, body, "PASS ")) {
            try out.passed.put(arena, body[5..], {});
        } else if (std.mem.startsWith(u8, body, "DONE ") or std.mem.startsWith(u8, body, "MODULE-SKIP ")) {
            done = true;
        } else if (std.mem.startsWith(u8, body, "MODULE-ERROR")) {
            try out.errors.append(arena, try arena.print("{s}: {s}", .{ r.name, body }));
            done = true;
        }
    }
    if (!done) try out.errors.append(arena, try arena.print("{s}: crashed", .{r.name}));
    var slices: Bytes = "?";
    var tail = std.mem.splitBackwardsScalar(u8, text, '\n');
    while (tail.next()) |line| {
        if (std.mem.startsWith(u8, line, "\x1eSLICES ")) {
            slices = line["\x1eSLICES ".len..];
            break;
        }
    }
    std.debug.print("{s} {d} ms {s} slices\n", .{ r.name, r.ticks * poll_ms, slices });
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len >= 6 and std.mem.eql(u8, args[1], "--module")) return runModule(io, init.gpa, args[3], args[4], args[5], if (args.len > 6) args[6] else null);
    if (args.len < 3) return error.Usage;
    const root = args[1];
    // The machine's working directory is the worker's scratch, so `Lib` goes in absolute.
    const lib = try std.Io.Dir.cwd().realPathFileAlloc(io, args[2], arena);
    var update = false;
    var only: Bytes = "";
    var jobs: u32 = 2;
    var shard_k: u32 = 0;
    var shard_n: u32 = 1;
    var engine: ?Bytes = null;
    var kept: ?Bytes = null;
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--update")) {
            update = true;
        } else if (std.mem.eql(u8, a, "--only") and i + 1 < args.len) {
            i += 1;
            only = args[i];
        } else if (std.mem.eql(u8, a, "--jobs") and i + 1 < args.len) {
            i += 1;
            jobs = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, a, "--engine") and i + 1 < args.len) {
            i += 1;
            engine = args[i];
        } else if (std.mem.eql(u8, a, "--out") and i + 1 < args.len) {
            i += 1;
            kept = args[i];
        } else if (std.mem.eql(u8, a, "--shard") and i + 1 < args.len) {
            i += 1;
            const slash = std.mem.indexOfScalar(u8, args[i], '/') orelse return error.Usage;
            shard_k = try std.fmt.parseInt(u32, args[i][0..slash], 10);
            shard_n = try std.fmt.parseInt(u32, args[i][slash + 1 ..], 10);
        } else return error.Usage;
    }
    assert(jobs >= 1);
    assert(shard_k < shard_n);
    const where: Where = .{ .self = try std.process.executablePathAlloc(io, arena), .root = root, .lib = lib, .engine = engine, .out = kept };
    const all_modules = try readLines(io, arena, try std.fs.path.join(arena, &.{ root, "modules.txt" }));
    const left_out = try leftOut(io, arena, root);
    var names: std.ArrayList(Bytes) = .empty;
    for (all_modules, 0..) |m, n| {
        if (n % shard_n != shard_k) continue;
        if (left_out.contains(m)) continue;
        var prefixes = std.mem.splitScalar(u8, only, ',');
        while (prefixes.next()) |prefix| {
            if (!std.mem.startsWith(u8, m, prefix)) continue;
            try names.append(arena, m);
            break;
        }
    }
    var out: Outcome = .{};
    try runAll(io, arena, where, names.items, jobs, &out);
    try report(io, arena, root, names.items, &out, update);
}

/// The listed module that holds a test: `test.<package>.<module>` when `known` lists that
/// submodule of a package, otherwise `test.<module>`, up to the next dot.
fn moduleOf(id: Bytes, known: *const std.StringHashMapUnmanaged(void)) Bytes {
    const rest = if (std.mem.startsWith(u8, id, "test.")) id[5..] else id;
    const dot = std.mem.indexOfScalar(u8, rest, '.') orelse return rest;
    if (std.mem.indexOfScalarPos(u8, rest, dot + 1, '.')) |second| {
        if (known.contains(rest[0..second])) return rest[0..second];
    }
    assert(dot < rest.len);
    return rest[0..dot];
}

fn report(io: std.Io, arena: Allocator, root: Bytes, names: []const Bytes, out: *const Outcome, update: bool) !void {
    var ran: std.StringHashMapUnmanaged(void) = .empty;
    for (names) |n| try ran.put(arena, n, {});
    var known: std.StringHashMapUnmanaged(void) = .empty;
    for (try readLines(io, arena, try std.fs.path.join(arena, &.{ root, "modules.txt" }))) |m| try known.put(arena, m, {});
    // A left-out module's tests leave the score, its list and its denominator.
    const left_out = try leftOut(io, arena, root);
    const target = try without(arena, try readLines(io, arena, try std.fs.path.join(arena, &.{ root, "rustpython-passing.txt" })), &left_out, &known);
    const listed = try without(arena, try readLines(io, arena, try std.fs.path.join(arena, &.{ root, "expected-failures.txt" })), &left_out, &known);
    var listed_set: std.StringHashMapUnmanaged(void) = .empty;
    for (listed) |l| try listed_set.put(arena, l, {});
    var failing: std.ArrayList(Bytes) = .empty;
    var pass: u32 = 0;
    var total: u32 = 0;
    var surprises: u32 = 0;
    var stderr_buf: [4096]u8 = undefined;
    var ew = std.Io.File.stderr().writer(io, &stderr_buf);
    for (target) |id| {
        if (!ran.contains(moduleOf(id, &known))) continue;
        total += 1;
        if (out.passed.contains(id)) {
            pass += 1;
            if (listed_set.contains(id) and !update) {
                surprises += 1;
                try ew.interface.print("now passes, remove from expected-failures.txt: {s}\n", .{id});
            }
        } else {
            try failing.append(arena, id);
            if (!listed_set.contains(id) and !update) {
                surprises += 1;
                try ew.interface.print("regressed: {s}\n", .{id});
            }
        }
    }
    for (out.errors.items) |e| try ew.interface.print("module error: {s}\n", .{e});
    try ew.interface.print("passes {d} of {d} tests that RustPython passes\n", .{ pass, total });
    try ew.interface.flush();
    if (update) {
        var list: std.ArrayList(u8) = .empty;
        try list.appendSlice(arena, "# RustPython-passing tests that fail on Zembed (tools/pyregr.zig).\n");
        // Lines of modules outside this run stay, so `--only` and `--shard` update their part.
        var kept: std.ArrayList(Bytes) = .empty;
        for (listed) |id| if (!ran.contains(moduleOf(id, &known))) try kept.append(arena, id);
        try kept.appendSlice(arena, failing.items);
        std.mem.sort(Bytes, kept.items, {}, struct {
            fn lt(_: void, x: Bytes, y: Bytes) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.lt);
        for (kept.items) |id| try list.print(arena, "{s}\n", .{id});
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ root, "expected-failures.txt" }), .data = list.items });
        // The score counts every module, so a partial update keeps it whole.
        assert(kept.items.len <= target.len);
        const whole = target.len - kept.items.len;
        const score = try arena.print("# Python regression tests\n\nZembed passes {d} of the {d} CPython 3.15 tests that RustPython passes.\n", .{ whole, target.len });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(arena, &.{ root, "score.md" }), .data = score });
        return;
    }
    if (surprises > 0) return error.Surprises;
}
