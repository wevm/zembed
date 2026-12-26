//! Deterministic simulation of `shell.inspect` against execution (`src/shell/inspect.zig`),
//! one seed per generated script.
//!
//! Each seed generates a script from blocks whose classification the generator knows: a
//! utility with options it supports or rejects, a builtin, an unknown name, a registered
//! tool, a function that shadows a utility, a `cd` that makes a command reachable, a
//! substitution, a pipeline, a branch, a loop, a redirection to a path the grants allow or
//! deny, and constructs inspection must call dynamic, such as `eval`, `$cmd` and `env`.
//! The generator writes down each static command's arguments and option verdict and each
//! redirection's verdict, from the utilities' documented options and the grants, never from
//! the code under test.
//!
//! The sim inspects the script, then runs it once. An even seed runs as the SDK's `spawn`
//! does, with a host that runs `python -c` in the runtime and answers the registered tools.
//! Half the even seeds also leave the `left` utilities to the host, as `hostCommands` does.
//! An odd seed runs as `exec` does, with no host, so every such command fails with status
//! 127. The root declares `shell_dispatch`, so the interpreter reports the branch each
//! command took (`Shell.dispatch`).
//!
//! Checks:
//! - **Covered.** Each command execution reached appears in the report with the same name,
//!   the same kind and the same arguments. A command with no static entry of its name is
//!   covered only by a dynamic entry, and only in a script the generator marked dynamic.
//! - **Precise.** A script with no dynamic block has no dynamic entry and parses whole.
//! - **Expected.** Each static utility the generator wrote has the option verdict it
//!   recorded, and each redirection the grant verdict it recorded.
//!
//! Usage: inspect_sim [first_seed] [count], inspect_sim print first_seed count, or
//! inspect_sim script TEXT (or exec TEXT for `exec`), which prints the report and the
//! commands reached.
const std = @import("std");
const shell = @import("shell");
const files = @import("files");
const assert = std.debug.assert;
const Bytes = []const u8;

const fuel = 20_000_000;
const memory = 64 << 20;
const max_blocks = 8;
const access: files.Access = .{ .cwd = "/work", .read = "/work", .write = "/work" };
/// Names the host answers as registered tools.
const tools = [_]Bytes{ "deploy", "notify" };
/// Commands the runtime provides that a leaving case sends to the host, whatever their arguments.
const left = [_]Bytes{ "grep", "python3", "sort", "wc" };

/// A command a run reached: the branch the interpreter took, its name and arguments.
const Reach = struct { kind: shell.Reached, name: Bytes, args: []const Bytes };

/// The commands the current run reached. One thread runs the interpreter.
var reached: std.ArrayList(Reach) = .empty;
var reached_arena: ?std.mem.Allocator = null;

/// The hook `Shell.dispatch` calls (`src/shell/interp.zig`).
pub const shell_dispatch = struct {
    pub fn reached(kind: shell.Reached, name: Bytes, args: []const Bytes) void {
        const a = reached_arena orelse return;
        const copy = a.alloc(Bytes, args.len) catch @panic("out of memory");
        for (copy, args) |*c, arg| c.* = a.dupe(u8, arg) catch @panic("out of memory");
        const n = a.dupe(u8, name) catch @panic("out of memory");
        @This().record(.{ .kind = kind, .name = n, .args = copy }, a);
    }

    fn record(r: Reach, a: std.mem.Allocator) void {
        assert(r.name.len <= std.math.maxInt(u32));
        reached_list().append(a, r) catch @panic("out of memory");
    }
};

fn reached_list() *std.ArrayList(Reach) {
    return &reached;
}

fn isLeft(name: Bytes) bool {
    for (left) |l| if (std.mem.eql(u8, l, name)) return true;
    return false;
}

fn isTool(name: Bytes) bool {
    for (tools) |t| if (std.mem.eql(u8, t, name)) return true;
    return false;
}

/// Whether the SDK's `spawn` host runs a command in the runtime's Python: `python` or `python3`
/// with `-c` and a source, `-m` and a module, `-` or nothing for stdin, or a script's path
/// (src/sdk/script.zig, `Pass.execute`), stated here without the shell.
fn python(name: Bytes, args: []const Bytes) bool {
    assert(name.len > 0);
    const named = std.mem.eql(u8, name, "python") or std.mem.eql(u8, name, "python3");
    if (!named) return false;
    if (args.len == 0) return true;
    const first = args[0];
    if (std.mem.eql(u8, first, "-c") or std.mem.eql(u8, first, "-m")) return args.len >= 2;
    return std.mem.eql(u8, first, "-") or !std.mem.startsWith(u8, first, "-");
}

/// What the SDK passes `inspect` for each entry point: `exec`'s host answers no command.
fn inspectOptions(exec: bool) shell.InspectOptions {
    assert(tools.len > 0);
    if (exec) return .{};
    return .{ .registered = registered, .python = true };
}

fn registered(ctx: ?*anyopaque, name: Bytes) bool {
    assert(ctx == null);
    return isTool(name);
}

/// Answers as the SDK's `spawn` host does: Python runs `python -c` in the runtime
/// (src/sdk/script.zig), a registered tool answers its name, and every other command is unknown.
fn answer(ctx: ?*anyopaque, call: shell.Call, out: *std.Io.Writer, err: *std.Io.Writer) ?u8 {
    assert(ctx == null);
    assert(call.argv.len > 0);
    _ = err;
    if (python(call.argv[0], call.argv[1..])) {
        out.writeAll("python ok\n") catch return 1;
        return 0;
    }
    if (!isTool(call.argv[0])) return null;
    out.print("{s} ok\n", .{call.argv[0]}) catch return 1;
    return 0;
}

/// Seeds the volume every run starts from.
fn seed(volume: *files.Volume) !void {
    const put = struct {
        fn f(v: *files.Volume, path: Bytes, data: Bytes, mode: u32) !void {
            _ = try v.apply(access, .{ .op = .put, .path = path, .a = data });
            _ = try v.apply(access, .{ .op = .chmod, .path = path, .start = mode });
        }
    }.f;
    volume.now = 1_767_225_600 * std.time.ns_per_s;
    _ = try volume.apply(access, .{ .op = .mkdir, .path = "/work/sub", .whole = true });
    _ = try volume.apply(access, .{ .op = .mkdir, .path = "/work/bin", .whole = true });
    try put(volume, "/work/a.txt", "beta\nalpha\nbeta\ngamma\n", 0o644);
    try put(volume, "/work/sub/run.sh", "echo run\n", 0o755);
    try put(volume, "/work/bin/build", "echo build\n", 0o755);
}

/// The invocation of `sh -c` with `argv`, which the caller owns for the run's lifetime.
/// An `exec` run has no host, so every command for the host fails with status 127.
fn invocation(volume: *files.Volume, argv: *const [2]Bytes, exec: bool, leaves: bool) shell.Invocation {
    assert(!exec or !leaves);
    assert(std.mem.eql(u8, argv[0], "-c"));
    assert(argv[1].len <= std.math.maxInt(u32));
    return .{
        .argv = argv,
        .name = "bash",
        .tree = volume,
        .access = access,
        .hidden = if (leaves) &left else &.{},
        .fuel = fuel,
        .memory = memory,
        .host = if (exec) null else .{ .command = answer },
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len == 3 and std.mem.eql(u8, args[1], "script")) return show(init.gpa, args[2], false);
    if (args.len == 3 and std.mem.eql(u8, args[1], "exec")) return show(init.gpa, args[2], true);
    const print = args.len > 1 and std.mem.eql(u8, args[1], "print");
    const at: u32 = @intFromBool(print);
    const first = if (args.len > 1 + at) try std.fmt.parseInt(u64, args[1 + at], 10) else 0;
    const seeds = if (args.len > 2 + at) try std.fmt.parseInt(u64, args[2 + at], 10) else 100;
    assert(seeds > 0);
    var totals: Totals = .{};
    for (first..first + seeds) |n| {
        var case_arena: std.heap.ArenaAllocator = .init(init.gpa);
        defer case_arena.deinit();
        const case = try generate(case_arena.allocator(), n);
        if (print) {
            std.debug.print("#%%SEED {d}\n{s}#%%END\n", .{ n, case.script });
            continue;
        }
        check(case_arena.allocator(), case, &totals) catch |err| {
            std.debug.print("inspect sim: seed {d} failed: {t}\n{s}", .{ n, err, case.script });
            std.process.exit(1);
        };
    }
    if (print) return;
    std.debug.print(
        "inspect sim: {d} seeds from {d}, 0 failures, {d} commands reached, {d} entries, " ++
            "{d} dynamic scripts, {d} option verdicts, {d} path verdicts\n",
        .{
            seeds,          first,          totals.reached, totals.entries,
            totals.dynamic, totals.options, totals.paths,
        },
    );
}

/// The most entries one report lists, as `inspect` bounds it.
const max_entries = 4096;

const Totals = struct {
    reached: u64 = 0,
    entries: u64 = 0,
    dynamic: u64 = 0,
    options: u64 = 0,
    paths: u64 = 0,
};

/// A static utility the generator wrote and whether the utility takes its arguments.
const Expected = struct { argv: []const Bytes, options: bool };
/// A redirection's resolved path and whether the grants allow it.
const ExpectedPath = struct { path: Bytes, allowed: bool };

/// A generated script, whether any block is dynamic, and what the blocks before the first
/// dynamic one expect.
const Case = struct {
    /// Whether the case runs as `exec` does, with no host, rather than as `spawn` does.
    exec: bool,
    /// Whether the case leaves the `left` commands to the host.
    leaves: bool,
    script: Bytes,
    dynamic: bool,
    commands: []const Expected,
    paths: []const ExpectedPath,
};

/// A block of the script: its text, and whether inspection must call some of it dynamic.
const Block = struct {
    text: Bytes,
    dynamic: bool = false,
    /// A static utility of the block with its option verdict.
    expect: ?Expected = null,
    path: ?ExpectedPath = null,
    /// A function the block defines, which later blocks must not call as a utility.
    defines: ?Bytes = null,
};

/// A block that runs one static utility, with its argv after quote removal.
fn utility(comptime text: Bytes, comptime words: anytype, comptime options: bool) Block {
    comptime assert(text.len > 0);
    comptime assert(words.len > 0);
    return .{ .text = text, .expect = .{ .argv = &words, .options = options } };
}

/// A block whose one redirection opens `path`.
fn redirect(comptime text: Bytes, comptime path: Bytes, comptime allowed: bool) Block {
    comptime assert(text.len > 0);
    comptime assert(path[0] == '/');
    return .{ .text = text, .path = .{ .path = path, .allowed = allowed } };
}

const supported = [_]Block{
    utility("grep -n beta a.txt", .{ "grep", "-n", "beta", "a.txt" }, true),
    utility("sort -r a.txt", .{ "sort", "-r", "a.txt" }, true),
    utility("head -n 2 a.txt", .{ "head", "-n", "2", "a.txt" }, true),
    utility("tail -n 1 a.txt", .{ "tail", "-n", "1", "a.txt" }, true),
    utility("cut -c1-2 a.txt", .{ "cut", "-c1-2", "a.txt" }, true),
    utility("uniq -c a.txt", .{ "uniq", "-c", "a.txt" }, true),
    utility("ls -a", .{ "ls", "-a" }, true),
    utility("cat -n a.txt", .{ "cat", "-n", "a.txt" }, true),
    utility("seq 3", .{ "seq", "3" }, true),
    utility("rev a.txt", .{ "rev", "a.txt" }, true),
    utility("basename /x/y.txt .txt", .{ "basename", "/x/y.txt", ".txt" }, true),
    utility("sed -n 1p a.txt", .{ "sed", "-n", "1p", "a.txt" }, true),
    utility("awk '{print $1}' a.txt", .{ "awk", "{print $1}", "a.txt" }, true),
    utility("wc -l \"a.txt\"", .{ "wc", "-l", "a.txt" }, true),
    utility("g\\rep -c beta a.txt", .{ "grep", "-c", "beta", "a.txt" }, true),
};

/// Options GNU documents none of, which each utility rejects.
const unsupported = [_]Block{
    utility("grep --bogus x a.txt", .{ "grep", "--bogus", "x", "a.txt" }, false),
    utility("sort --frob a.txt", .{ "sort", "--frob", "a.txt" }, false),
    utility("wc -Z a.txt", .{ "wc", "-Z", "a.txt" }, false),
    utility("ls --nope", .{ "ls", "--nope" }, false),
    utility("head -Q a.txt", .{ "head", "-Q", "a.txt" }, false),
    utility("uniq --zzz a.txt", .{ "uniq", "--zzz", "a.txt" }, false),
    utility("basename --zzz x", .{ "basename", "--zzz", "x" }, false),
    utility("rev --qq a.txt", .{ "rev", "--qq", "a.txt" }, false),
    utility("'tail' --qq a.txt", .{ "tail", "--qq", "a.txt" }, false),
};

/// Blocks with no dynamic part and no option verdict to check.
const plain = [_]Block{
    .{ .text = "echo hi" },
    .{ .text = "printf '%s\\n' x" },
    .{ .text = "true; :" },
    .{ .text = "test -f a.txt && echo yes" },
    .{ .text = "frob x" },
    .{ .text = "deploy now" },
    .{ .text = "echo hi | notify" },
    .{ .text = "ls() { echo mine; }; ls", .defines = "ls" },
    .{ .text = "wc() { echo counted; }\nwc -l a.txt", .defines = "wc" },
    utility("(cd /bin && ./ls -d .)", .{ "./ls", "-d", "." }, true),
    utility("echo $(seq 2)", .{ "seq", "2" }, true),
    utility("n=$(grep -c beta a.txt)", .{ "grep", "-c", "beta", "a.txt" }, true),
    utility("echo \"$(echo `seq 1`)\"", .{ "seq", "1" }, true),
    utility("cat a.txt | sort | uniq -c", .{ "uniq", "-c" }, true),
    .{ .text = "grep -q zeta a.txt || echo none" },
    .{ .text = "true && wc -c a.txt" },
    redirect("echo hi > /work/out.txt", "/work/out.txt", true),
    redirect("seq 2 >> /work/log.txt", "/work/log.txt", true),
    redirect("echo x > /etc/denied", "/etc/denied", false),
    redirect("sort < /work/a.txt", "/work/a.txt", true),
    redirect("wc -l < /etc/hosts", "/etc/hosts", false),
    .{ .text = "for f in a.txt; do wc -c \"$f\"; done" },
    .{ .text = "if test -f a.txt; then head -n 1 a.txt; fi" },
    .{ .text = "case a in a) tail -n 1 a.txt;; esac" },
    .{ .text = "while false; do frob; done" },
    redirect("{ echo grouped; } > /work/g.txt", "/work/g.txt", true),
    .{ .text = "alias q=seq; q 2" },
    .{ .text = "(mkdir -p made && cd made && ls)" },
    .{ .text = "python3 -c 'print(1)'" },
    redirect("python -c 'print(2)' > /work/py.txt", "/work/py.txt", true),
    .{ .text = "python3 tool.py || echo missing" },
    .{ .text = "python3 -V || python3 -m json.tool < /work/a.txt" },
    .{ .text = "python3 -c || python3 -m || echo 'print(5)' | python3 -" },
    .{ .text = "python3() { echo shadow; }; python3 -c 'print(3)'", .defines = "python3" },
};

/// Blocks inspection must report as dynamic in part.
const dynamic = [_]Block{
    .{ .text = "cmd=seq; $cmd 2", .dynamic = true },
    .{ .text = "eval 'seq 2'", .dynamic = true },
    .{ .text = "env seq 2", .dynamic = true },
    .{ .text = "seq 2 | xargs echo", .dynamic = true },
    .{ .text = "bash -c 'echo hi'", .dynamic = true },
    .{ .text = "trap 'echo bye' EXIT", .dynamic = true },
    .{ .text = "shopt -s expand_aliases; alias s=seq\ns 2", .dynamic = true },
    .{ .text = "PATH=/usr/bin:/bin; seq 2", .dynamic = true },
    .{ .text = "source /work/sub/run.sh", .dynamic = true },
    .{ .text = "(cd sub && ./run.sh)", .dynamic = true },
    .{ .text = "(cd bin && build)", .dynamic = true },
    .{
        .text = "if true; then cat() { echo c; }; fi; cat a.txt",
        .dynamic = true,
        .defines = "cat",
    },
    .{ .text = "find . -name a.txt -exec wc -c {} \\;", .dynamic = true },
    .{ .text = "command seq 2", .dynamic = true },
    .{ .text = "py=python3; $py -c 'print(4)'", .dynamic = true },
    .{ .text = "python3 -c \"$code\"", .dynamic = true },
    .{ .text = "tee mine.sh < sub/run.sh > /dev/null; chmod +x mine.sh; mine.sh", .dynamic = true },
    .{ .text = "cp sub/run.sh runner; runner", .dynamic = true },
};

/// Whether a block calls `name` as a command, so a function of that name would shadow it.
fn calls(b: Block, name: Bytes) bool {
    assert(name.len > 0);
    assert(b.text.len > 0 or b.defines == null);
    var words = std.mem.tokenizeAny(u8, b.text, " \n;|&(){}$'\"`");
    while (words.next()) |w| if (std.mem.eql(u8, w, name)) return true;
    return false;
}

fn generate(a: std.mem.Allocator, n: u64) !Case {
    var prng: std.Random.DefaultPrng = .init(n);
    assert(max_blocks > 0);
    assert(supported.len > 0);
    assert(unsupported.len > 0);
    const r = prng.random();
    var text: std.ArrayList(u8) = .empty;
    var commands: std.ArrayList(Expected) = .empty;
    var paths: std.ArrayList(ExpectedPath) = .empty;
    var defined: std.ArrayList(Bytes) = .empty;
    var dyn = false;
    const count = 1 + r.uintLessThan(u32, max_blocks);
    var placed: u32 = 0;
    for (0..count * 8) |_| {
        if (placed == count) break;
        const pool: []const Block = switch (r.uintLessThan(u32, 8)) {
            0, 1 => &supported,
            2 => &unsupported,
            3, 4, 5 => &plain,
            else => if (r.uintLessThan(u32, 3) == 0) &dynamic else &plain,
        };
        const b = pool[r.uintLessThan(usize, pool.len)];
        const shadowed = for (defined.items) |d| {
            if (calls(b, d)) break true;
        } else false;
        if (shadowed) continue;
        // An earlier call in a loop or a branch would make the name dynamic.
        if (b.defines) |d| if (calls(.{ .text = text.items }, d)) continue;
        placed += 1;
        // A function defined in a branch leaves every call of its name dynamic, earlier
        // ones too, so their verdicts no longer hold.
        if (b.defines) |d| if (b.dynamic) {
            var kept: u32 = 0;
            for (commands.items) |e| {
                if (std.mem.eql(u8, e.argv[0], d)) continue;
                commands.items[kept] = e;
                kept += 1;
            }
            commands.items.len = kept;
        };
        try text.appendSlice(a, b.text);
        try text.append(a, '\n');
        if (b.defines) |d| try defined.append(a, d);
        if (!dyn and !b.dynamic) {
            if (b.expect) |e| try commands.append(a, e);
            if (b.path) |p| try paths.append(a, p);
        }
        dyn = dyn or b.dynamic;
    }
    assert(placed <= count);
    assert(text.items.len > 0 or placed == 0);
    return .{
        .exec = n % 2 == 1,
        .leaves = n % 4 == 2,
        .script = text.items,
        .dynamic = dyn,
        .commands = commands.items,
        .paths = paths.items,
    };
}
/// Inspects and runs one case, then checks the report against the run and the generator.
fn check(a: std.mem.Allocator, case: Case, totals: *Totals) !void {
    assert(case.script.len > 0);
    var safe: std.heap.SafeAllocator = .init(std.heap.page_allocator, .{});
    {
        const gpa = safe.allocator();
        var volume = files.Volume.init(gpa);
        defer volume.deinit();
        try seed(&volume);
        const argv = [2]Bytes{ "-c", case.script };
        const run = invocation(&volume, &argv, case.exec, case.leaves);
        var inspection = try shell.inspect(gpa, run, case.script, inspectOptions(case.exec));
        defer inspection.deinit();
        reached_arena = a;
        defer reached_arena = null;
        reached = .empty;
        var result = try shell.process(gpa, run);
        defer result.deinit();
        const report = inspection.report;
        totals.reached += reached.items.len;
        totals.entries += report.commands.len;
        totals.dynamic += @intFromBool(case.dynamic);
        errdefer dump(a, &report);
        for (reached.items) |r| try covered(&report, case, r);
        if (!case.dynamic) try precise(&report);
        for (case.commands) |e| if (!case.leaves or !isLeft(e.argv[0])) try expected(&report, e);
        for (case.paths) |p| try expectedPath(&report, p);
        totals.options += case.commands.len;
        totals.paths += case.paths.len;
    }
    if (safe.deinit() != 0) return error.Leak;
}

fn dump(a: std.mem.Allocator, report: *const shell.Report) void {
    var out: std.Io.Writer.Allocating = .init(a);
    report.write(&out.writer) catch return;
    std.debug.print("report: {s}\n", .{out.written()});
    for (reached.items) |r| {
        std.debug.print("reached {t} {s} {f}\n", .{ r.kind, r.name, std.json.fmt(r.args, .{}) });
    }
}

/// The kind inspection must report for a branch the interpreter took. A script or a path
/// that names no utility is dynamic.
fn kindOf(r: Reach, leaves: bool) ?shell.Kind {
    assert(r.name.len > 0 or r.kind == .missing);
    return switch (r.kind) {
        .function => .function,
        .builtin => .builtin,
        .utility => .utility,
        .host => hostKind(r, leaves),
        .missing => .unknown,
        .script, .path => null,
    };
}

/// The kind of a command the `spawn` host answered: Python, a registered tool, or the host,
/// which takes a left command before either.
fn hostKind(r: Reach, leaves: bool) shell.Kind {
    assert(r.kind == .host);
    assert(r.name.len > 0);
    if (leaves and isLeft(r.name)) return .unknown;
    if (python(r.name, r.args)) return .utility;
    return if (isTool(r.name)) .tool else .unknown;
}

fn same(x: []const Bytes, y: []const Bytes) bool {
    assert(x.len <= std.math.maxInt(u32));
    assert(y.len <= std.math.maxInt(u32));
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

/// A command the run reached has an entry of its name, kind and arguments, or a dynamic one.
fn covered(report: *const shell.Report, case: Case, r: Reach) !void {
    const want = kindOf(r, case.leaves);
    assert(report.commands.len <= max_entries);
    var any_dynamic = false;
    for (report.commands) |e| {
        any_dynamic = any_dynamic or e.kind == .dynamic;
        const name = e.name orelse continue;
        if (!std.mem.eql(u8, name, r.name)) continue;
        if (e.kind == .dynamic) return;
        if (want == null or e.kind != want.?) continue;
        if (e.argv) |args| if (!same(args[1..], r.args)) continue;
        return;
    }
    // A command a dynamic block ran, such as `env seq` or a script's own commands.
    if (case.dynamic and any_dynamic) return;
    std.debug.print("uncovered: {t} {s} {f}\n", .{ r.kind, r.name, std.json.fmt(r.args, .{}) });
    return error.Uncovered;
}

/// A script with no dynamic block parses whole and resolves every name, except where an
/// earlier command may have written a file the name resolves to.
fn precise(report: *const shell.Report) !void {
    assert(report.commands.len <= max_entries);
    assert(report.complete or report.syntax != null);
    if (!report.complete) return error.Imprecise;
    for (report.commands) |e| {
        if (e.kind != .dynamic) continue;
        if (e.reason == .files or e.reason == .directory) continue;
        std.debug.print("imprecise: {?s} {?t}\n", .{ e.name, e.reason });
        return error.Imprecise;
    }
}

fn expected(report: *const shell.Report, want: Expected) !void {
    assert(want.argv.len > 0);
    assert(report.commands.len <= max_entries);
    for (report.commands) |e| {
        const args = e.argv orelse continue;
        if (!same(args, want.argv)) continue;
        if (e.kind == .dynamic and e.reason == .files) return;
        if (e.options == want.options) return;
        const name = want.argv[0];
        std.debug.print("options of {s}: {?} want {}\n", .{ name, e.options, want.options });
        return error.Options;
    }
    std.debug.print("missing entry: {f}\n", .{std.json.fmt(want.argv, .{})});
    return error.Missing;
}

fn expectedPath(report: *const shell.Report, want: ExpectedPath) !void {
    assert(want.path[0] == '/');
    assert(report.commands.len <= max_entries);
    for (report.commands) |e| for (e.paths) |p| {
        if (!std.mem.eql(u8, p.path, want.path)) continue;
        if (p.allowed == want.allowed) return;
        std.debug.print("path {s}: {?} want {}\n", .{ want.path, p.allowed, want.allowed });
        return error.Grant;
    };
    std.debug.print("missing path: {s}\n", .{want.path});
    return error.Missing;
}

/// Prints the report of `script` and the commands a run of it reached.
fn show(gpa: std.mem.Allocator, script: Bytes, exec: bool) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var volume = files.Volume.init(gpa);
    defer volume.deinit();
    try seed(&volume);
    const argv = [2]Bytes{ "-c", script };
    const run = invocation(&volume, &argv, exec, false);
    var inspection = try shell.inspect(gpa, run, script, inspectOptions(exec));
    defer inspection.deinit();
    var out: std.Io.Writer.Allocating = .init(a);
    try inspection.report.write(&out.writer);
    std.debug.print("{s}\n", .{out.written()});
    reached_arena = a;
    defer reached_arena = null;
    reached = .empty;
    var result = try shell.process(gpa, run);
    defer result.deinit();
    for (reached.items) |r| {
        const args = std.json.fmt(r.args, .{});
        std.debug.print("reached {t} {s} {f}\n", .{ r.kind, r.name, args });
    }
    std.debug.print("status {d}\n{s}{s}", .{ result.exit_code, result.stdout, result.stderr });
}
