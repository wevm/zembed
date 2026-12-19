//! Runs test262 on zembed, the measure of its parity with djs: `zig build test262 -Dtest262=PATH`.
//!
//! The suite follows `oracle.lock`. The skip rules come from `tests/test262.toml` at
//! earendil-works/djs `21eda41a` (MIT or Apache-2.0, notice in `LICENSE-djs`).
//!
//! Each test runs in a fresh realm restored from the realm image, as a Code Mode cell starts, in
//! strict script code unless marked `noStrict` or `raw`, or as a module for `flags: [module]`.
//! With `--all`, unflagged scripts must also pass as classic scripts in a fresh realm.
//! The harness files go first, then
//! the test. `print` and a `$262` with `global`, `detachArrayBuffer`, and `evalScript` are the
//! host's. A test fails on an uncaught exception, on a negative test that does not throw its
//! error type in its phase, on an async test that prints no `Test262:AsyncTestComplete`, or after
//! 200 million units of fuel, or 20 s without a result in one script mode.
//!
//! Workers run the tests in child processes, so a crash fails one test and the run goes on.
//! `tests/test262/zembed-failures.txt` lists every failing test with its first error line. The run
//! fails when a test outside the list fails, a listed test passes, or a listed test fails with
//! another first error line than the list records, as quickjs-ng's `run-test262` reports a
//! changed error. A wall-clock timeout depends on the machine, so a test listed or failing as
//! `timed out` may fail either way. `--update` rewrites the list. `--shard I/N` runs every Nth test from the Ith,
//! so CI splits the run across jobs.
//!
//! `--all` runs each file once, including djs's exclusions. It never updates the active list.
//! `--kcov DIR` starts each worker under kcov, which writes the share's line coverage of
//! `src` to `DIR/worker-K`. kcov follows no exec, so the parent cannot trace its workers.
//! test262 ROOT EXPECTED [--all | --update] [--only PREFIX] [--jobs N] [--shard I/N] [--kcov DIR]
//! test262 --upstream OUTPUT
//! test262 --pin ROOT [OUTPUT]
//! test262 --apply REVISION ACTIVE ALL
//! test262 --worker ROOT LIST OUT
//! test262 --test ROOT TEST
const std = @import("std");
const assert = std.debug.assert;
const js = @import("js");

/// The runner loads modules through zembed's linker (`src/compiler.zig`, `modules`).
pub const zembed_modules = true;
const cell_mod = @import("cell");

const Value = js.heap.Value;
const Vm = js.vm.Vm;

const skip_flags = [_][]const u8{ "noStrict", "CanBlockIsFalse", "CanBlockIsTrue" };
const skip_paths = [_][]const u8{
    "intl402/",                                 "annexB/",
    "staging/",                                 "built-ins/Temporal/",
    "built-ins/SharedArrayBuffer/",             "built-ins/Atomics/",
    "built-ins/ShadowRealm/",                   "built-ins/AbstractModuleSource/",
    "language/comments/hashbang/use-strict.js", "language/eval-code/direct/",
};
/// Feature globs: a trailing `*` matches any rest.
const skip_features = [_][]const u8{
    "Intl-*",            "Intl.*",                "intl-normative-optional", "Temporal",
    "SharedArrayBuffer", "Atomics*",              "ShadowRealm",             "tail-call-optimization",
    "IsHTMLDDA",         "cross-realm",           "caller",                  "legacy-regexp",
    "__getter__",        "__setter__",            "import-defer",            "import-text",
    "import-bytes",      "source-phase-imports*", "host-gc-required",
};
/// Text that marks a test skipped outside comments when no identifier character precedes it: a
/// direct eval, conservatively, and the realm tests without the `cross-realm` tag.
const skip_scans = [_][]const u8{ "$262.createRealm(", "eval(" };

/// The fuel one test may spend: cells count calls and jumps.
const fuel: u64 = 200_000_000;

const host_prelude =
    \\(function () {
    \\  let out = ''
    \\  const log = line => { out += (out ? '\n' : '') + line }
    \\  const buffer = ArrayBuffer.prototype
    \\  const detached = Object.getOwnPropertyDescriptor(buffer, 'detached').get
    \\  const transfer = buffer.transfer
    \\  const hidden = (k, v) => Object.defineProperty(globalThis, k, { value: v, configurable: true })
    \\  hidden('__t262_log', () => out)
    \\  hidden('__t262_name', (e) => {
    \\    if (e !== null && (typeof e === 'object' || typeof e === 'function')) {
    \\      try { return String(e.constructor && e.constructor.name) + '\n' + String(e) } catch { return 'Object\n?' }
    \\    }
    \\    return 'value\n' + String(e)
    \\  })
    \\  const then = Function.prototype.call.bind(Promise.prototype.then)
    \\  hidden('__t262_watch', (p) => then(p, () => log('#ok'), (e) => log('#err ' + __t262_name(e))))
    \\  Object.defineProperty(globalThis, 'print', {
    \\    value: (...a) => { log(a.join(' ')) }, writable: true, configurable: true,
    \\  })
    \\  Object.defineProperty(globalThis, '$262', {
    \\    value: {
    \\      global: globalThis,
    \\      gc() {},
    \\      agent: {},
    \\      createRealm() {
    \\        const realm = this.makeRealm()
    \\        realm.detachArrayBuffer = this.detachArrayBuffer
    \\        realm.makeRealm = this.makeRealm
    \\        realm.createRealm = this.createRealm
    \\        realm.global.$262 = realm
    \\        return realm
    \\      },
    \\      detachArrayBuffer(b) { if (!detached.call(b)) transfer.call(b, 0) },
    \\    },
    \\    writable: true, configurable: true,
    \\  })
    \\})()
;

const Meta = struct {
    flags: []const []const u8 = &.{},
    includes: []const []const u8 = &.{},
    features: []const []const u8 = &.{},
    negative_phase: []const u8 = "",
    negative_type: []const u8 = "",

    fn has(meta: Meta, flag: []const u8) bool {
        for (meta.flags) |f| if (std.mem.eql(u8, f, flag)) return true;
        return false;
    }
};

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 3 and std.mem.eql(u8, args[1], "--upstream")) return upstream(init, args[2]);
    if (args.len == 5 and std.mem.eql(u8, args[1], "--apply")) return applyPin(init, args[2..]);
    if ((args.len == 3 or args.len == 4) and std.mem.eql(u8, args[1], "--pin")) {
        const implied = try impliedFeatures(init.io, arena, args[2]);
        var lines: std.ArrayList(u8) = .empty;
        var outputs: std.ArrayList(u8) = .empty;
        for ([_]bool{ false, true }) |all| {
            const options: Options = .{ .root = args[2], .expected = "", .self = args[0], .all = all };
            const paths = try activeTests(init.io, arena, options, implied);
            if (paths.items.len == 0) return error.EmptySelection;
            const line = try selection(arena, paths.items, all);
            try lines.appendSlice(arena, line);
            const key = if (all) "all" else "active";
            try outputs.print(arena, "{s}={s}\n", .{ key, line[0..64] });
        }
        if (args.len == 4) {
            try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = args[3], .data = outputs.items });
        }
        return std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = manifest, .data = lines.items });
    }
    if (args.len >= 5 and std.mem.eql(u8, args[1], "--worker")) {
        return worker(init.io, arena, args[2], args[3], args[4], args.len > 5 and std.mem.eql(u8, args[5], "--all"));
    }
    if (args.len == 3 and std.mem.eql(u8, args[1], "--script")) return script(init.io, arena, args[2]);
    if (args.len == 4 and std.mem.eql(u8, args[1], "--test")) {
        var cache: std.StringHashMapUnmanaged([]const u8) = .empty;
        var one: ?cell_mod.Cell = null;
        defer if (one) |*c| c.close();
        const r = try runTest(init.io, arena, arena, args[2], args[3], &cache, &one, true, null);
        std.debug.print("{s}\n", .{if (r.len == 0) "pass" else r});
        return;
    }
    if (args.len < 3) {
        std.debug.print("usage: test262 ROOT EXPECTED [--update] [--only PREFIX] [--jobs N]\n", .{});
        std.process.exit(2);
    }
    var options: Options = .{ .root = args[1], .expected = args[2], .self = args[0] };
    var i: usize = 3;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--all")) options.all = true;
        if (std.mem.eql(u8, args[i], "--update")) options.update = true;
        if (std.mem.eql(u8, args[i], "--only") and i + 1 < args.len) options.only = args[i + 1];
        if (std.mem.eql(u8, args[i], "--kcov") and i + 1 < args.len) options.kcov = args[i + 1];
        if (std.mem.eql(u8, args[i], "--jobs") and i + 1 < args.len) {
            options.jobs = try std.fmt.parseInt(u32, args[i + 1], 10);
        }
        if (std.mem.eql(u8, args[i], "--shard") and i + 1 < args.len) {
            const text = args[i + 1];
            const slash = std.mem.indexOfScalar(u8, text, '/') orelse return error.InvalidShard;
            options.shard_index = try std.fmt.parseInt(u32, text[0..slash], 10);
            options.shard_count = try std.fmt.parseInt(u32, text[slash + 1 ..], 10);
            if (options.shard_count == 0 or options.shard_index >= options.shard_count) return error.InvalidShard;
        }
    }
    assert(options.jobs > 0);
    const ok = try drive(init.io, arena, options);
    if (!ok) std.process.exit(1);
}

const Options = struct {
    root: []const u8,
    expected: []const u8,
    self: []const u8,
    all: bool = false,
    update: bool = false,
    only: []const u8 = "",
    jobs: u32 = 4,
    shard_index: u32 = 0,
    shard_count: u32 = 1,
    /// The directory of each worker's kcov report, or empty to run workers directly.
    kcov: []const u8 = "",
};

/// Lists the active tests, runs them in workers, and compares their failures with the list.
fn drive(io: std.Io, arena: std.mem.Allocator, options: Options) !bool {
    const implied = try impliedFeatures(io, arena, options.root);
    const all = try activeTests(io, arena, options, implied);
    if (options.only.len == 0) {
        const pins = try std.Io.Dir.cwd().readFileAlloc(io, manifest, arena, .limited(256));
        const line = try selection(arena, all.items, options.all);
        if (std.mem.indexOf(u8, pins, line) == null) return error.ActiveTestsChanged;
    }
    // A shard keeps every Nth test, and an update needs the whole run.
    if (options.update and (options.all or options.shard_count != 1 or options.only.len != 0))
        return error.PartialUpdate;
    var tests: std.ArrayList([]const u8) = .empty;
    for (all.items, 0..) |path, index| {
        if (index % options.shard_count == options.shard_index) try tests.append(arena, path);
    }
    std.debug.print("test262: {d} tests\n", .{tests.items.len});
    if (options.kcov.len != 0) try std.Io.Dir.cwd().createDirPath(io, options.kcov);
    const results = try runWorkers(io, arena, options, tests.items);
    assert(results.len == tests.items.len);
    if (options.kcov.len != 0) try mergeCoverage(io, arena, options);
    var failures: std.ArrayList(u8) = .empty;
    var failed: u32 = 0;
    for (tests.items, results) |path, r| {
        if (r.len == 0) continue;
        failed += 1;
        try failures.print(arena, "{s}: {s}\n", .{ path, r });
    }
    std.debug.print("test262: {d} pass, {d} fail\n", .{ tests.items.len - failed, failed });
    if (options.all) {
        std.debug.print("{s}", .{failures.items});
        return failed == 0;
    }
    if (options.update) {
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = options.expected, .data = failures.items });
        return true;
    }
    return compare(io, arena, options, tests.items, results);
}

const manifest = "tests/test262/selection.sha256";

fn checkHex(value: []const u8, length: u32) !void {
    if (value.len != length) return error.InvalidPin;
    for (value) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return error.InvalidPin,
    };
}

fn revision(lock: []u8) ![]u8 {
    var lines = std.mem.tokenizeScalar(u8, lock, '\n');
    while (lines.next()) |line| {
        var row = std.mem.tokenizeAny(u8, line, " \t");
        if (!std.mem.eql(u8, row.next() orelse continue, "test262")) continue;
        _ = row.next() orelse return error.InvalidPin;
        const sha = row.next() orelse return error.InvalidPin;
        try checkHex(sha, 40);
        const start = @intFromPtr(sha.ptr) - @intFromPtr(lock.ptr);
        return lock[start..][0..40];
    }
    return error.MissingPin;
}

fn upstream(init: std.process.Init, output: []const u8) !void {
    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    const lock = try cwd.readFileAlloc(init.io, "oracle.lock", arena, .limited(64 << 10));
    const current = try revision(lock);
    const result = try std.process.run(arena, init.io, .{
        .argv = &.{ "git", "ls-remote", "--exit-code", "https://github.com/tc39/test262.git", "HEAD" },
        .stdout_limit = .limited(1024),
    });
    if (!result.term.success()) return error.UpstreamUnavailable;
    const latest = std.mem.sliceTo(result.stdout, '\t');
    try checkHex(latest, 40);
    std.debug.print("Test262: {s} -> {s}\n", .{ current, latest });
    if (!std.mem.eql(u8, current, latest)) {
        const data = try arena.print("revision={s}\n", .{latest});
        try cwd.writeFile(init.io, .{ .sub_path = output, .data = data });
    }
}

/// The write job receives only the three digests from the read-only test job.
fn applyPin(init: std.process.Init, values: []const []const u8) !void {
    const arena = init.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    try checkHex(values[0], 40);
    try checkHex(values[1], 64);
    try checkHex(values[2], 64);
    const lock = try cwd.readFileAlloc(init.io, "oracle.lock", arena, .limited(64 << 10));
    @memcpy(try revision(lock), values[0]);
    const data = try arena.print("{s}  active\n{s}  all\n", .{ values[1], values[2] });
    try cwd.writeFile(init.io, .{ .sub_path = manifest, .data = data });
    try cwd.writeFile(init.io, .{ .sub_path = "oracle.lock", .data = lock });
}

/// Pin the sorted paths before sharding. Equal counts can hide a missing test.
fn selection(arena: std.mem.Allocator, paths: []const []const u8, all: bool) ![]const u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    for (paths) |path| {
        hash.update(path);
        hash.update("\n");
    }
    const digest = std.fmt.bytesToHex(hash.finalResult(), .lower);
    return arena.print("{s}  {s}\n", .{ digest, if (all) "all" else "active" });
}

/// The first error line of a test that ran past its wall-clock limit.
const timed_out = "timed out";

/// Reports each test whose outcome differs from the expected list. True when none does.
fn compare(io: std.Io, arena: std.mem.Allocator, options: Options, tests: []const []const u8, results: []const []const u8) !bool {
    const text = std.Io.Dir.cwd().readFileAlloc(io, options.expected, arena, .limited(64 << 20)) catch "";
    var expected: std.StringHashMapUnmanaged([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOf(u8, line, ": ") orelse continue;
        try expected.put(arena, line[0..colon], line[colon + 2 ..]);
    }
    var bad: u32 = 0;
    for (tests, results) |path, r| {
        const listed = expected.get(path);
        if (r.len > 0 and listed == null) {
            bad += 1;
            std.debug.print("new failure: {s}: {s}\n", .{ path, r });
        } else if (r.len == 0 and listed != null) {
            bad += 1;
            std.debug.print("now passes: {s}\n", .{path});
        } else if (listed) |message| if (!std.mem.eql(u8, message, r) and
            !std.mem.eql(u8, message, timed_out) and !std.mem.eql(u8, r, timed_out))
        {
            bad += 1;
            std.debug.print("changed failure: {s}: {s}, listed as {s}\n", .{ path, r, message });
        };
    }
    assert(bad <= tests.len);
    return bad == 0;
}

/// The features each harness file implies, from `harness/features.yml`.
fn impliedFeatures(io: std.Io, arena: std.mem.Allocator, root: []const u8) !std.StringHashMapUnmanaged([]const []const u8) {
    var out: std.StringHashMapUnmanaged([]const []const u8) = .empty;
    const path = try std.fs.path.join(arena, &.{ root, "harness", "features.yml" });
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(1 << 20));
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (line.len == 0 or line[0] == '#') continue;
        try out.put(arena, std.mem.trim(u8, line[0..colon], " "), try inlineList(arena, line[colon + 1 ..]));
    }
    return out;
}

/// The items of a YAML flow list such as `[a, b]`.
fn inlineList(arena: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    const t = std.mem.trim(u8, text, " \r");
    if (t.len < 2 or t[0] != '[') return &.{};
    var items: std.ArrayList([]const u8) = .empty;
    var parts = std.mem.splitScalar(u8, t[1 .. std.mem.lastIndexOfScalar(u8, t, ']') orelse t.len], ',');
    while (parts.next()) |p| {
        const item = std.mem.trim(u8, p, " '\"");
        if (item.len > 0) try items.append(arena, item);
    }
    return items.items;
}

/// Reads a test's frontmatter: its flags, includes, features, and negative expectation.
fn parseMeta(arena: std.mem.Allocator, text: []const u8) !Meta {
    var meta: Meta = .{};
    const start = std.mem.indexOf(u8, text, "/*---") orelse return meta;
    const end = std.mem.indexOfPos(u8, text, start, "---*/") orelse return meta;
    // A test may end its lines with CR alone, as `line-terminator-normalisation-CR.js` does.
    var lines = std.mem.tokenizeAny(u8, text[start + 5 .. end], "\r\n");
    var list: ?*[]const []const u8 = null;
    var block: std.ArrayList([]const u8) = .empty;
    var in_negative = false;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, " \r");
        if (list) |l| {
            const item = std.mem.trim(u8, line, " ");
            if (std.mem.startsWith(u8, item, "- ")) {
                try block.append(arena, std.mem.trim(u8, item[2..], " '\""));
                continue;
            }
            l.* = block.items;
            block = .empty;
            list = null;
        }
        if (line.len > 0 and line[0] != ' ') in_negative = false;
        const field = struct {
            fn of(l: []const u8, name: []const u8) ?[]const u8 {
                if (!std.mem.startsWith(u8, l, name) or l.len <= name.len or l[name.len] != ':') return null;
                return l[name.len + 1 ..];
            }
        }.of;
        const slots = [_]struct { []const u8, *[]const []const u8 }{
            .{ "flags", &meta.flags }, .{ "includes", &meta.includes }, .{ "features", &meta.features },
        };
        for (slots) |s| if (field(line, s[0])) |rest| {
            if (std.mem.trim(u8, rest, " ").len == 0) list = s[1] else s[1].* = try inlineList(arena, rest);
        };
        if (field(line, "negative") != null) in_negative = true;
        if (in_negative) {
            const t = std.mem.trim(u8, line, " ");
            if (field(t, "phase")) |v| meta.negative_phase = std.mem.trim(u8, v, " ");
            if (field(t, "type")) |v| meta.negative_type = std.mem.trim(u8, v, " ");
        }
    }
    if (list) |l| l.* = block.items;
    return meta;
}

fn globMatch(glob: []const u8, name: []const u8) bool {
    if (std.mem.endsWith(u8, glob, "*")) return std.mem.startsWith(u8, name, glob[0 .. glob.len - 1]);
    return std.mem.eql(u8, glob, name);
}

/// True when `needle` occurs in `text` outside comments with no identifier character before it.
fn scanCode(text: []const u8, needle: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        if (std.mem.startsWith(u8, text[i..], "//")) {
            i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse return false;
            continue;
        }
        if (std.mem.startsWith(u8, text[i..], "/*")) {
            i = (std.mem.indexOfPos(u8, text, i + 2, "*/") orelse return false) + 2;
            continue;
        }
        if (std.mem.startsWith(u8, text[i..], needle)) {
            const before = if (i == 0) ' ' else text[i - 1];
            if (!(std.ascii.isAlphanumeric(before) or before == '_' or before == '$')) return true;
        }
        i += 1;
    }
    return false;
}

/// Whether djs's rules skip the test at `rel` with source `text`.
fn skipped(rel: []const u8, text: []const u8, meta: Meta, implied: std.StringHashMapUnmanaged([]const []const u8)) bool {
    for (skip_flags) |f| if (meta.has(f)) return true;
    for (skip_paths) |p| if (std.mem.startsWith(u8, rel, p)) return true;
    for (meta.features) |f| for (skip_features) |g| if (globMatch(g, f)) return true;
    for (meta.includes) |inc| if (implied.get(inc)) |fs| for (fs) |f| for (skip_features) |g| {
        if (globMatch(g, f)) return true;
    };
    for (skip_scans) |s| if (scanCode(text, s)) return true;
    return false;
}

/// Every test under `test/` that djs runs, by path relative to `test/`, sorted.
fn activeTests(io: std.Io, arena: std.mem.Allocator, options: Options, implied: std.StringHashMapUnmanaged([]const []const u8)) !std.ArrayList([]const u8) {
    const test_dir = try std.fs.path.join(arena, &.{ options.root, "test" });
    var dir = try std.Io.Dir.cwd().openDir(io, test_dir, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    var out: std.ArrayList([]const u8) = .empty;
    var scratch: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer scratch.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.path, ".js")) continue;
        if (std.mem.indexOf(u8, entry.path, "_FIXTURE") != null) continue;
        if (!std.mem.startsWith(u8, entry.path, options.only)) continue;
        _ = scratch.reset(.retain_capacity);
        const a = scratch.allocator();
        const text = try dir.readFileAlloc(io, entry.path, a, .limited(16 << 20));
        const meta = try parseMeta(a, text);
        if (!options.all and skipped(entry.path, text, meta, implied)) continue;
        try out.append(arena, try arena.dupe(u8, entry.path));
    }
    std.mem.sort([]const u8, out.items, {}, lessThan);
    return out;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Splits `tests` over `options.jobs` workers and returns each test's failure, empty for a pass.
/// A worker that dies fails the test it was running and a new one takes the rest of its share,
/// and a worker that finishes no test in `stall_ticks` polls is killed as timed out.
fn runWorkers(io: std.Io, arena: std.mem.Allocator, options: Options, tests: []const []const u8) ![]const []const u8 {
    const results = try arena.alloc([]const u8, tests.len);
    @memset(results, "not run");
    // Parallel shards must never read another run's result files.
    const work_dir = try arena.print("/tmp/zembed-test262-{d}", .{std.c.getpid()});
    try std.Io.Dir.cwd().createDir(io, work_dir, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, work_dir) catch {};
    const shares = try arena.alloc(Share, options.jobs);
    const per = (tests.len + options.jobs - 1) / options.jobs;
    var live: u32 = 0;
    for (shares, 0..) |*s, k| {
        s.* = .{ .from = @min(k * per, tests.len), .to = @min((k + 1) * per, tests.len) };
        s.list = try arena.print("{s}/list-{d}.txt", .{ work_dir, k });
        s.out = try arena.print("{s}/out-{d}.txt", .{ work_dir, k });
        if (s.from < s.to) {
            s.pid = try startWorker(io, arena, options, tests[s.from..s.to], s, k);
            live += 1;
        }
        s.index = @intCast(k);
    }
    while (live > 0) {
        try std.Io.sleep(io, .fromMilliseconds(tick_ms), .awake);
        for (shares) |*s| {
            if (s.pid == 0) continue;
            const reason = poll(io, s) orelse continue;
            live -= 1;
            const done = try collect(io, arena, s.out, tests[s.from..s.to], results[s.from..s.to], reason);
            s.from += done;
            if (s.from < s.to) {
                s.pid = try startWorker(io, arena, options, tests[s.from..s.to], s, s.index);
                s.size = 0;
                s.stalled = 0;
                live += 1;
            }
        }
    }
    return results;
}

/// Merges the workers' kcov reports into `DIR/all`, which one later merge reads whole.
fn mergeCoverage(io: std.Io, arena: std.mem.Allocator, options: Options) !void {
    assert(options.kcov.len != 0);
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(arena, &.{ "kcov", "--merge", try arena.print("{s}/all", .{options.kcov}) });
    for (0..options.jobs) |k| {
        const dir = try arena.print("{s}/worker-{d}", .{ options.kcov, k });
        std.Io.Dir.cwd().access(io, dir, .{}) catch continue;
        try argv.append(arena, dir);
    }
    assert(argv.items.len > 3);
    const result = try std.process.run(arena, io, .{ .argv = argv.items });
    if (!result.term.success()) return error.CoverageMergeFailed;
}

const tick_ms = 100;
/// Polls without progress before a worker's test counts as timed out: 20 s.
const stall_ticks = 200;

const Share = struct {
    from: usize,
    to: usize,
    pid: std.c.pid_t = 0,
    list: []const u8 = "",
    out: []const u8 = "",
    size: u64 = 0,
    stalled: u32 = 0,
    index: u32 = 0,
};

/// Returns why share `s`'s worker ended, or null while it runs and makes progress.
fn poll(io: std.Io, s: *Share) ?[]const u8 {
    var status: c_int = 0;
    if (std.c.waitpid(s.pid, &status, 1) == s.pid) {
        s.pid = 0;
        return "crashed the engine";
    }
    const size = (std.Io.Dir.cwd().statFile(io, s.out, .{}) catch return null).size;
    if (size != s.size) {
        s.size = size;
        s.stalled = 0;
        return null;
    }
    s.stalled += 1;
    if (s.stalled < stall_ticks) return null;
    std.posix.kill(s.pid, .KILL) catch {};
    _ = std.c.waitpid(s.pid, &status, 0);
    s.pid = 0;
    return timed_out;
}

fn startWorker(io: std.Io, arena: std.mem.Allocator, options: Options, tests: []const []const u8, share: *const Share, index: usize) !std.c.pid_t {
    var text: std.ArrayList(u8) = .empty;
    for (tests) |t| try text.print(arena, "{s}\n", .{t});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = share.list, .data = text.items });
    const argv = [_][]const u8{ options.self, "--worker", options.root, share.list, share.out, "--all" };
    const direct = if (options.all) argv[0..] else argv[0..5];
    var command: std.ArrayList([]const u8) = .empty;
    if (options.kcov.len != 0) {
        const src = try std.Io.Dir.cwd().realPathFileAlloc(io, "src", arena);
        try command.appendSlice(arena, &.{
            "kcov",
            try arena.print("--include-path={s}", .{src}),
            "--exclude-pattern=.test.zig,test_host.zig",
            try arena.print("{s}/worker-{d}", .{ options.kcov, index }),
        });
    }
    try command.appendSlice(arena, direct);
    const child = try std.process.spawn(io, .{ .argv = command.items });
    return child.id.?;
}

/// Reads a worker's output into `results` and returns how many tests it finished. A test it
/// started and never finished crashed the worker.
fn collect(io: std.Io, arena: std.mem.Allocator, out: []const u8, tests: []const []const u8, results: [][]const u8, reason: []const u8) !usize {
    const text = std.Io.Dir.cwd().readFileAlloc(io, out, arena, .limited(256 << 20)) catch "";
    var done: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (done >= tests.len) break;
        if (std.mem.eql(u8, line, "+")) {
            results[done] = "";
        } else if (std.mem.startsWith(u8, line, "- ")) {
            results[done] = try arena.dupe(u8, line[2..]);
        } else continue;
        done += 1;
    }
    // The worker died, or was killed, in the test after the last one it reported.
    if (done < tests.len) {
        results[done] = reason;
        done += 1;
    }
    return done;
}

/// Runs each test in `list` and appends `+` or `- REASON` to `out` after each, flushed, so a
/// crash leaves every finished result behind.
fn worker(io: std.Io, arena: std.mem.Allocator, root: []const u8, list: []const u8, out: []const u8, all: bool) !void {
    const names = try std.Io.Dir.cwd().readFileAlloc(io, list, arena, .limited(64 << 20));
    var file = try std.Io.Dir.cwd().createFile(io, out, .{});
    defer file.close(io);
    var buf: [4096]u8 = undefined;
    var w = file.writerStreaming(io, &buf);
    var harness: std.StringHashMapUnmanaged([]const u8) = .empty;
    var scratch: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer scratch.deinit();
    // One cell runs every test of the worker, recycled before each (`Cell.recycle`), so a test
    // that leaks into the realm of the next one fails that test as a host's cells would.
    var cell: ?cell_mod.Cell = null;
    defer if (cell) |*c| c.close();
    var lines = std.mem.splitScalar(u8, names, '\n');
    while (lines.next()) |rel| {
        if (rel.len == 0) continue;
        _ = scratch.reset(.retain_capacity);
        const reason = runTest(io, arena, scratch.allocator(), root, rel, &harness, &cell, all, &w.interface) catch |err|
            @errorName(err);
        if (reason.len == 0) try w.interface.writeAll("+\n") else {
            const first = reason[0 .. std.mem.indexOfScalar(u8, reason, '\n') orelse reason.len];
            try w.interface.print("- {s}\n", .{first[0..@min(first.len, 300)]});
        }
        try w.interface.flush();
    }
}

fn harnessFile(io: std.Io, arena: std.mem.Allocator, root: []const u8, name: []const u8, cache: *std.StringHashMapUnmanaged([]const u8)) ![]const u8 {
    if (cache.get(name)) |t| return t;
    const path = try std.fs.path.join(arena, &.{ root, "harness", name });
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(4 << 20));
    try cache.put(arena, try arena.dupe(u8, name), text);
    return text;
}

/// Runs one test and returns why it failed, or an empty string when it passed.
fn runTest(
    io: std.Io,
    arena: std.mem.Allocator,
    a: std.mem.Allocator,
    root: []const u8,
    rel: []const u8,
    cache: *std.StringHashMapUnmanaged([]const u8),
    cell: *?cell_mod.Cell,
    all: bool,
    progress: ?*std.Io.Writer,
) ![]const u8 {
    const path = try std.fs.path.join(a, &.{ root, "test", rel });
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(16 << 20));
    const meta = try parseMeta(a, text);
    var src: std.ArrayList(u8) = .empty;
    const module = meta.has("module");
    if (!meta.has("raw")) {
        for ([_][]const u8{ "assert.js", "sta.js" }) |h| try src.appendSlice(a, try harnessFile(io, arena, root, h, cache));
        if (meta.has("async")) try src.appendSlice(a, try harnessFile(io, arena, root, "doneprintHandle.js", cache));
        for (meta.includes) |h| try src.appendSlice(a, try harnessFile(io, arena, root, h, cache));
    }
    const classic = meta.has("noStrict") or meta.has("raw");
    const first = try runVariant(io, a, path, rel, text, src.items, meta, cell, classic);
    if (first.len != 0 or !all or module or classic or meta.has("onlyStrict")) return first;
    // A blank line resets the watchdog for the second realm. Only a verdict advances collect.
    if (progress) |writer| {
        try writer.writeByte('\n');
        try writer.flush();
    }
    const second = try runVariant(io, a, path, rel, text, src.items, meta, cell, true);
    if (second.len != 0) return a.print("classic: {s}", .{second});
    return "";
}

fn runVariant(io: std.Io, a: std.mem.Allocator, path: []const u8, rel: []const u8, text: []const u8, harness: []const u8, meta: Meta, cell: *?cell_mod.Cell, classic: bool) ![]const u8 {
    const module = meta.has("module");
    // Test directives affect only the test, never the harness functions that call eval.
    if (cell.*) |*c| c.recycle() catch {
        c.close();
        cell.* = null;
    };
    if (cell.* == null) {
        cell.* = cell_mod.Cell.open(.{ .memory_bytes = 256 << 20, .seed = 1 }) catch
            return "out of memory at open";
    }
    const vm = cell.*.?.vm;
    vm.fuel = std.math.maxInt(u64);
    vm.sources[1] = .{ .name = "<host>", .text = host_prelude };
    vm.sources[2] = .{ .name = rel, .text = text };
    const imports = module or std.mem.indexOf(u8, text, "import") != null;
    if (imports and js.module.enable(vm, a) != .value) return "modules failed to start";
    var files: Files = .{ .io = io, .a = a, .entry = path, .entry_src = text };
    const loader: js.module.Loader = .{ .ctx = &files, .resolve = Files.resolve, .load = Files.load };
    js.module.setLoader(vm, &loader);
    if (js.evaluate(vm, a, host_prelude, .script, 1) != .value) return "host prelude failed";
    try installScript(vm);
    var agents: [17]js.vm.Agent = @splat(.{});
    defer vm.agents = &.{};
    const can_block = !meta.has("CanBlockIsFalse");
    if (!can_block or std.mem.indexOf(u8, text, "$262.agent") != null or
        std.mem.indexOf(u8, harness, "$262.agent") != null)
    {
        vm.agents = &agents;
        const setup = "globalThis.__setupAgents = " ++ @embedFile("agents.js");
        if (js.evaluate(vm, a, setup, .script, 1) != .value) return "agent setup failed";
        const start = try global(vm, "__setupAgents");
        const park = try js.vm.getProp(vm, Value.object(vm.realm.js), try vm.key("installPark"));
        const transfer = try js.builtins.newNative(vm, js.builtins.nativeId("%transferAgent"));
        const tick = js.call(vm, start, .undefined, &.{ transfer, park, Value.boolean(can_block) });
        if (tick != .value) return "agent initialization failed";
        vm.extra_roots[0] = tick.value;
    }
    vm.fuel = fuel;
    if (harness.len > 0 and js.evaluate(vm, a, harness, .classic_script, 1) != .value) {
        return "harness failed";
    }
    if (!module) {
        return judge(a, vm, meta, module, js.evaluate(vm, a, text, if (classic) .classic_script else .script, 2));
    }
    // Loading combines parsing and linking. Check the entry alone before a negative link test.
    if (std.mem.eql(u8, meta.negative_phase, "parse") or
        std.mem.eql(u8, meta.negative_phase, "resolution"))
    {
        var diag: js.compiler.Diagnostic = .{};
        var entries: std.ArrayList(u8) = .empty;
        var message: [256]u8 = undefined;
        const len: u32 = @intCast(text.len);
        const cell_text = try vm.heap.rawCell(.bytes, len);
        vm.heap.headerMut(cell_text).len = len;
        @memcpy(vm.heap.rawMut(u8, cell_text)[0..len], text);
        _ = js.compiler.compileModule(a, &vm.heap, text, cell_text, path, &diag, &entries, &message) catch |err| switch (err) {
            error.Syntax => return judge(a, vm, meta, module, .{ .syntax = diag }),
            else => return err,
        };
        if (std.mem.eql(u8, meta.negative_phase, "parse")) return "expected parse error";
    }
    const loaded = js.module.load(vm, a, &loader, path);
    if (loaded == .threw and std.mem.eql(u8, meta.negative_phase, "resolution")) {
        const t = try nameOf(a, vm, loaded.threw);
        return if (std.mem.eql(u8, firstLine(t), meta.negative_type)) "" else restLine(t);
    }
    if (loaded != .value) return judge(a, vm, .{}, module, loaded);
    const key = try utf8(a, vm, loaded.value);
    return judge(a, vm, meta, module, js.module.evaluate(vm, a, key));
}

/// The module loader of a test: keys are paths, and a specifier resolves against the
/// directory of the module that imports it.
const Files = struct {
    io: std.Io,
    a: std.mem.Allocator,
    entry: []const u8,
    entry_src: []const u8,

    fn resolve(ctx: *anyopaque, specifier: []const u8, referrer: ?[]const u8) ?[]const u8 {
        const f: *Files = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, specifier, "<module source>")) return "test262:empty.wasm";
        // The entry names itself, from the current directory, as a relative root gives it.
        if (referrer == null and std.mem.eql(u8, specifier, f.entry)) {
            return std.fs.path.resolve(f.a, &.{specifier}) catch null;
        }
        // A script's `import()` has no referrer and resolves against the test's directory.
        const from = referrer orelse f.entry;
        const dir = std.fs.path.dirname(from) orelse ".";
        return std.fs.path.resolve(f.a, &.{ dir, specifier }) catch null;
    }

    fn load(ctx: *anyopaque, key: []const u8) ?[]const u8 {
        const f: *Files = @ptrCast(@alignCast(ctx));
        if (std.mem.eql(u8, key, "test262:empty.wasm")) return "\x00asm\x01\x00\x00\x00";
        const entry = std.fs.path.resolve(f.a, &.{f.entry}) catch return null;
        if (std.mem.eql(u8, key, entry)) return f.entry_src;
        return std.Io.Dir.cwd().readFileAlloc(f.io, key, f.a, .limited(16 << 20)) catch null;
    }
};

/// Save only live slots. Workers share a heap but never another agent's stack.
fn schedule(a: std.mem.Allocator, vm: *Vm, initial: js.Outcome) !js.Outcome {
    var id: u32 = 0;
    var outcome = initial;
    while (vm.transfer != null or id != 0) {
        const next = vm.transfer orelse 0;
        if (vm.transfer != null) {
            if (outcome != .out_of_fuel) return error.AgentDidNotPause;
            vm.agents[id] = .{
                .stack = try a.dupe(Value, vm.stack[0..vm.sp]),
                .frames = try a.dupe(js.vm.Frame, vm.frames[0..vm.fp]),
                .handlers = try a.dupe(js.vm.Handler, vm.handlers[0..vm.nh]),
                .paused = vm.paused,
                .exception = vm.exception,
            };
            vm.fuel = vm.remaining;
            vm.transfer = null;
        } else if (outcome != .value) return outcome;
        id = next;
        const saved = vm.agents[id];
        vm.agents[id] = .{};
        vm.selectRealm(0);
        vm.sp = @intCast(saved.stack.len);
        vm.fp = @intCast(saved.frames.len);
        vm.nh = @intCast(saved.handlers.len);
        @memcpy(vm.stack[0..vm.sp], saved.stack);
        @memcpy(vm.frames[0..vm.fp], saved.frames);
        @memcpy(vm.handlers[0..vm.nh], saved.handlers);
        vm.paused = saved.paused;
        vm.exception = saved.exception;
        const entry = vm.entry;
        vm.entry = .undefined;
        outcome = if (vm.fp == 0) js.call(vm, entry, .undefined, &.{}) else js.proceed(vm);
    }
    return outcome;
}

/// Decides a test's result from how its source ended and what it printed.
fn judge(a: std.mem.Allocator, vm: *Vm, meta: Meta, module: bool, initial: js.Outcome) ![]const u8 {
    const outcome = try schedule(a, vm, initial);
    const negative = meta.negative_type.len > 0;
    const runtime = negative and std.mem.eql(u8, meta.negative_phase, "runtime");
    switch (outcome) {
        .syntax => |d| {
            if (std.mem.eql(u8, meta.negative_phase, "parse") and
                std.mem.eql(u8, d.name, meta.negative_type)) return "";
            return a.print("{s}: {s}", .{ d.name, d.message });
        },
        .threw => |e| {
            const t = try nameOf(a, vm, e);
            if (runtime and std.mem.eql(u8, firstLine(t), meta.negative_type)) return "";
            return restLine(t);
        },
        .out_of_fuel => return "ran out of fuel",
        .out_of_memory => return "out of memory",
        .exited => return "exited",
        .value => |v| {
            if (module) {
                vm.extra_roots[2] = v;
                const watch = try global(vm, "__t262_watch");
                _ = js.call(vm, watch, .undefined, &.{vm.extra_roots[2]});
            }
        },
    }
    vm.fuel = fuel;
    while (true) {
        if (js.runJobs(vm) == .out_of_fuel) {
            if (vm.transfer == null) return "ran out of fuel in jobs";
            if (try schedule(a, vm, .out_of_fuel) != .value) return "agent job failed";
        }
        if (vm.agents.len == 0) break;
        const tick = try schedule(a, vm, js.call(vm, vm.extra_roots[0], .undefined, &.{}));
        if (tick != .value) return "agent timer failed";
        if (tick.value == Value.boolean(false)) break;
    }
    const log = try printed(a, vm);
    if (module) {
        if (std.mem.indexOf(u8, log, "#err ")) |at| {
            const t = log[at + 5 ..];
            if (runtime and std.mem.eql(u8, firstLine(t), meta.negative_type)) return "";
            return restLine(t);
        }
    }
    if (negative) return a.print("expected {s} in phase {s}", .{ meta.negative_type, meta.negative_phase });
    if (meta.has("async")) {
        if (std.mem.indexOf(u8, log, "Test262:AsyncTestFailure:")) |at| return log[at..];
        if (std.mem.indexOf(u8, log, "Test262:AsyncTestComplete") == null) return "async test did not complete";
    }
    return "";
}

fn firstLine(t: []const u8) []const u8 {
    return t[0 .. std.mem.indexOfScalar(u8, t, '\n') orelse t.len];
}

fn restLine(t: []const u8) []const u8 {
    const nl = std.mem.indexOfScalar(u8, t, '\n') orelse return t;
    return t[nl + 1 ..];
}

fn installScript(vm: *Vm) !void {
    const host = try global(vm, "$262");
    if (vm.realm.modules != 0) {
        const key = try vm.key("AbstractModuleSource");
        const ctor = try js.vm.getProp(vm, Value.object(vm.realm.modules), key);
        try js.vm.setOwn(vm, host, key, ctor, 0);
    }
    const create = try js.vm.getProp(vm, Value.object(vm.realm.js), try vm.key("createRealm"));
    try js.vm.setOwn(vm, host, try vm.key("makeRealm"), create, 0);
    const f = try js.builtins.newNative(vm, js.builtins.nativeId("%evalScript"));
    try js.vm.setOwn(vm, host, try vm.key("evalScript"), f, 0);
    const dda = try js.builtins.newNative(vm, js.builtins.nativeId("%IsHTMLDDA"));
    try js.vm.setOwn(vm, host, try vm.key("IsHTMLDDA"), dda, 0);
}

fn global(vm: *Vm, name: []const u8) !Value {
    vm.fuel = std.math.maxInt(u64);
    return js.vm.getProp(vm, Value.object(vm.realm.global), try vm.key(name));
}

/// `NAME\nTEXT` for thrown value `e`: its constructor's name and its string form.
fn nameOf(a: std.mem.Allocator, vm: *Vm, e: Value) ![]const u8 {
    vm.extra_roots[2] = e;
    const f = try global(vm, "__t262_name");
    const r = js.call(vm, f, .undefined, &.{vm.extra_roots[2]});
    if (r != .value or !r.value.isString()) return "Unknown\nthrew a value that has no string form";
    return utf8(a, vm, r.value);
}

/// What the test printed, one line per `print`.
fn printed(a: std.mem.Allocator, vm: *Vm) ![]const u8 {
    const f = try global(vm, "__t262_log");
    const r = js.call(vm, f, .undefined, &.{});
    if (r != .value or !r.value.isString()) return "";
    return utf8(a, vm, r.value);
}

fn utf8(a: std.mem.Allocator, vm: *Vm, s: Value) ![]const u8 {
    assert(s.isString());
    var aw: std.Io.Writer.Allocating = .init(a);
    try vm.heap.writeUtf8(s.payload(), &aw.writer);
    return aw.written();
}

/// Runs one file as strict script code and prints how it ended, to reduce a failing test.
fn script(io: std.Io, arena: std.mem.Allocator, path: []const u8) !void {
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20));
    var c = try cell_mod.Cell.open(.{ .memory_bytes = 64 << 20, .seed = 1 });
    defer c.close();
    c.vm.sources[2] = .{ .name = path, .text = text };
    c.vm.sources[1] = .{ .name = "<host>", .text = host_prelude };
    _ = js.evaluate(c.vm, arena, host_prelude, .script, 1);
    try installScript(c.vm);
    c.vm.fuel = fuel;
    const r = try judge(arena, c.vm, .{}, false, js.evaluate(c.vm, arena, text, .script, 2));
    std.debug.print("{s}\nprinted: {s}\n", .{ if (r.len == 0) "pass" else r, try printed(arena, c.vm) });
}
