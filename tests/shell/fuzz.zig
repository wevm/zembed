//! The shell's fuzz targets: the parser, the interpreter and each language or utility that
//! reads bytes a script supplies. Every input runs through `shell.process` on a fresh
//! private volume, as a sandbox runs a script, so a target reaches its parser the way a
//! caller does.
//!
//! An input holds up to three parts split by NUL bytes. The first is the script for the
//! `script` and `parse` targets, and otherwise the file `/work/p`, whose lines name the tool
//! and its arguments. The second is standard input and `/work/in`, the third `/work/b`.
//!
//! The oracle, for every input: no panic, no safety-check trap, no failed assertion, no
//! leaked allocation (`std.testing.allocator`), no run past `hang_ns` of wall time, output
//! within the memory bound, an exit status that GNU documents for the tool, a message on
//! standard error whenever that status reports trouble, and a volume whose every entry
//! still answers `lstat`.
//!
//! `zig build test-corpora` runs each committed corpus (`tests/shell/fuzz/<target>.txt`)
//! once from one binary. `zig build fuzz-shell -Dshell-fuzz=NAME --fuzz=N` builds a binary of
//! one target and searches it, since the fuzzer searches only the first fuzz test of a binary. A corpus file holds entries split by
//! a line `%%`, and a line `--` splits an entry's parts.
const std = @import("std");
const shell = @import("shell");
const files = @import("files");
const assert = std.debug.assert;
const testing = std.testing;
const Bytes = []const u8;

/// The wall time an input may take before the watchdog reports a hang.
const hang_ns: i64 = 10 * std.time.ns_per_s;
/// The most input bytes a run reads.
const max_input = 8 << 10;
const fuel = 500_000;
const memory = 8 << 20;
const access: files.Access = .{ .cwd = "/work", .read = "/work", .write = "/work" };
const env = [_]shell.Entry{
    .{ .name = "PATH", .value = "/usr/local/bin:/usr/bin:/bin" },
    .{ .name = "HOME", .value = "/work" },
    .{ .name = "TZ", .value = "UTC" },
    .{ .name = "LC_ALL", .value = "C" },
};

/// A tool a target runs, with the exit statuses GNU documents for it. An empty `ok` allows
/// any status, as a program can choose its own (`exit 7` in awk, `q5` in sed).
const Tool = struct {
    name: Bytes,
    ok: []const u8 = &.{},
    /// Statuses that report trouble, which come with a message on standard error.
    trouble: []const u8 = &.{},
    /// The short option that silences the messages of trouble, such as `grep -s`. 0xff
    /// matches no short option, for a tool silenced only by a long one (`rg --no-messages`).
    silent: u8 = 0,
};

const Target = struct {
    name: Bytes,
    corpus: Bytes,
    /// The tools the first line of `/work/p` picks from. Empty runs `script` alone.
    tools: []const Tool = &.{},
    /// The script for a target without tools, which reads `/work/p` itself.
    script: Bytes = "",
    /// The directory the tool runs in.
    dir: Bytes = "/work",
};

const ok2 = &[_]u8{ 0, 1, 2 };
const ok1 = &[_]u8{ 0, 1 };

const regex_tools = [_]Tool{
    .{ .name = "grep", .silent = 's', .ok = ok2, .trouble = &.{2} },
    .{ .name = "egrep", .silent = 's', .ok = ok2, .trouble = &.{2} },
    .{ .name = "fgrep", .silent = 's', .ok = ok2, .trouble = &.{2} },
    .{ .name = "rg", .silent = 0xff, .ok = ok2, .trouble = &.{2} },
};

const text_tools = [_]Tool{
    .{ .name = "sort", .ok = ok2, .trouble = &.{2} },
    .{ .name = "uniq", .ok = ok1, .trouble = &.{1} },
    .{ .name = "cut", .ok = ok1, .trouble = &.{1} },
    .{ .name = "tr", .ok = ok1, .trouble = &.{1} },
    .{ .name = "paste", .ok = ok1, .trouble = &.{1} },
    .{ .name = "nl", .ok = ok1, .trouble = &.{1} },
    .{ .name = "fold", .ok = ok1, .trouble = &.{1} },
    .{ .name = "fmt", .ok = ok1, .trouble = &.{1} },
    .{ .name = "column", .ok = ok1, .trouble = &.{1} },
    .{ .name = "comm", .ok = ok1, .trouble = &.{1} },
    .{ .name = "head", .ok = ok1, .trouble = &.{1} },
    .{ .name = "tail", .ok = ok1, .trouble = &.{1} },
    .{ .name = "wc", .ok = ok1, .trouble = &.{1} },
    .{ .name = "rev", .ok = ok1, .trouble = &.{1} },
    .{ .name = "tac", .ok = ok1, .trouble = &.{1} },
    .{ .name = "expand", .ok = ok1, .trouble = &.{1} },
    .{ .name = "unexpand", .ok = ok1, .trouble = &.{1} },
    .{ .name = "cat", .ok = ok1, .trouble = &.{1} },
    .{ .name = "tee", .ok = ok1, .trouble = &.{1} },
    .{ .name = "xargs" },
};

const binary_tools = [_]Tool{
    .{ .name = "base64", .ok = ok1, .trouble = &.{1} },
    .{ .name = "base32", .ok = ok1, .trouble = &.{1} },
    .{ .name = "xxd" },
    .{ .name = "od", .ok = ok1, .trouble = &.{1} },
    .{ .name = "hexdump", .ok = ok1, .trouble = &.{1} },
    .{ .name = "strings", .ok = ok1, .trouble = &.{1} },
    .{ .name = "dd", .ok = ok1, .trouble = &.{1} },
    .{ .name = "gzip", .ok = ok2, .trouble = &.{1} },
    .{ .name = "gunzip", .ok = ok2, .trouble = &.{1} },
    .{ .name = "zcat", .ok = ok2, .trouble = &.{1} },
    .{ .name = "cksum", .ok = ok1, .trouble = &.{1} },
    .{ .name = "md5sum", .ok = ok1, .trouble = &.{1} },
    .{ .name = "sha256sum", .ok = ok1, .trouble = &.{1} },
    .{ .name = "b2sum", .ok = ok1, .trouble = &.{1} },
    .{ .name = "shasum", .ok = ok1, .trouble = &.{1} },
};

const compare_tools = [_]Tool{
    .{ .name = "diff", .ok = ok2, .trouble = &.{2} },
    .{ .name = "cmp", .silent = 's', .ok = ok2, .trouble = &.{2} },
    .{ .name = "comm", .ok = ok1, .trouble = &.{1} },
};

const scalar_tools = [_]Tool{
    .{ .name = "expr", .ok = &.{ 0, 1, 2, 3 }, .trouble = &.{ 2, 3 } },
    .{ .name = "test", .ok = ok2, .trouble = &.{2} },
    .{ .name = "[", .ok = ok2, .trouble = &.{2} },
    .{ .name = "seq", .ok = ok1, .trouble = &.{1} },
    .{ .name = "numfmt", .ok = ok2, .trouble = &.{2} },
    .{ .name = "factor", .ok = ok1, .trouble = &.{1} },
    .{ .name = "basename", .ok = ok1, .trouble = &.{1} },
    .{ .name = "dirname", .ok = ok1, .trouble = &.{1} },
    .{ .name = "sleep", .ok = ok1, .trouble = &.{1} },
    .{ .name = "timeout" },
};

const file_tools = [_]Tool{
    .{ .name = "ls", .ok = ok2, .trouble = &.{2} },
    .{ .name = "stat", .ok = ok1, .trouble = &.{1} },
    .{ .name = "du", .ok = ok1, .trouble = &.{1} },
    .{ .name = "cp", .ok = ok1, .trouble = &.{1} },
    .{ .name = "mv", .ok = ok1, .trouble = &.{1} },
    .{ .name = "rm", .silent = 'f', .ok = ok1, .trouble = &.{1} },
    .{ .name = "mkdir", .ok = ok1, .trouble = &.{1} },
    .{ .name = "touch", .ok = ok1, .trouble = &.{1} },
    .{ .name = "chmod", .silent = 'f', .ok = ok1, .trouble = &.{1} },
    .{ .name = "ln", .ok = ok1, .trouble = &.{1} },
    .{ .name = "readlink", .silent = 'q', .ok = ok1 },
    .{ .name = "realpath", .silent = 'q', .ok = ok1, .trouble = &.{1} },
    .{ .name = "mktemp", .silent = 'q', .ok = ok1, .trouble = &.{1} },
    .{ .name = "rmdir", .ok = ok1, .trouble = &.{1} },
};

const targets = [_]Target{
    .{ .name = "script", .corpus = @embedFile("fuzz/script.txt") },
    .{ .name = "parse", .corpus = @embedFile("fuzz/parse.txt") },
    .{ .name = "awk", .corpus = @embedFile("fuzz/awk.txt"), .tools = &.{
        .{ .name = "awk", .trouble = &.{2} },
    } },
    .{ .name = "sed", .corpus = @embedFile("fuzz/sed.txt"), .tools = &.{.{ .name = "sed" }} },
    .{ .name = "jq", .corpus = @embedFile("fuzz/jq.txt"), .tools = &.{
        .{ .name = "jq", .trouble = &.{ 2, 3 } },
    } },
    .{ .name = "regex", .corpus = @embedFile("fuzz/regex.txt"), .tools = &regex_tools },
    .{ .name = "glob", .corpus = @embedFile("fuzz/glob.txt"), .script =
    \\shopt -s extglob globstar
    \\pat=$(</work/p) s=$(</work/in)
    \\cd /work/d
    \\for f in $pat; do printf '<%s>\n' "$f"; done
    \\case $s in $pat) echo case;; esac
    \\[[ $s == $pat ]] && echo match
    \\echo "${s//$pat/R}" "${s#$pat}" "${s##$pat}" "${s%$pat}" "${s%%$pat}" "${s/#$pat}"
    \\shopt -s nullglob dotglob nocaseglob; echo $pat
    },
    .{ .name = "arith", .corpus = @embedFile("fuzz/arith.txt"), .script =
    \\v=$(</work/in) e=$(</work/p) a=(1 2 3)
    \\echo "$(( e ))"
    \\(( e )); echo $?
    \\let "$e"; echo $? "${a[@]}"
    \\echo "${v:e:e}" "$[ $e ]"
    \\declare -i n="$e"; echo "$n"
    },
    .{ .name = "printf", .corpus = @embedFile("fuzz/printf.txt"), .tools = &.{
        .{ .name = "printf", .ok = ok2, .trouble = &.{2} },
        .{ .name = "echo", .ok = &.{0} },
    } },
    .{ .name = "find", .corpus = @embedFile("fuzz/find.txt"), .dir = "/work/d", .tools = &.{
        .{ .name = "find", .ok = ok1, .trouble = &.{1} },
        .{ .name = "fd", .ok = ok2 },
    } },
    .{ .name = "date", .corpus = @embedFile("fuzz/date.txt"), .tools = &.{
        .{ .name = "date", .ok = ok1, .trouble = &.{1} },
        .{ .name = "touch", .ok = ok1, .trouble = &.{1} },
    } },
    .{ .name = "text", .corpus = @embedFile("fuzz/text.txt"), .tools = &text_tools },
    .{ .name = "binary", .corpus = @embedFile("fuzz/binary.txt"), .tools = &binary_tools },
    .{ .name = "compare", .corpus = @embedFile("fuzz/compare.txt"), .tools = &compare_tools },
    .{ .name = "scalar", .corpus = @embedFile("fuzz/scalar.txt"), .tools = &scalar_tools },
    .{ .name = "files", .corpus = @embedFile("fuzz/files.txt"), .dir = "/work/d", .tools = &file_tools },
    .{ .name = "git", .corpus = @embedFile("fuzz/git.txt"), .dir = "/work/r", .tools = &.{
        .{ .name = "git" },
    } },
};

/// The files every run starts with, besides the input's parts.
const tree = [_]struct { path: Bytes, data: Bytes }{
    .{ .path = "/work/d/a.txt", .data = "alpha\nbeta\ngamma\n" },
    .{ .path = "/work/d/b.c", .data = "int main(void) { return 0; }\n" },
    .{ .path = "/work/d/.hidden", .data = "h\n" },
    .{ .path = "/work/d/sub/x.md", .data = "# x\n\ttab\n" },
    .{ .path = "/work/d/sub/deep/y", .data = "" },
};

/// The watchdog's view of the input under test, shared with its thread.
const Watch = struct {
    started: std.atomic.Value(i64) = .init(0),
    input: [max_input]u8 = undefined,
    len: u32 = 0,
    name: Bytes = "",
    running: bool = false,
};

var watch: Watch = .{};

fn watchdog() void {
    const io = testing.io;
    while (true) {
        io.sleep(.fromMilliseconds(250), .awake) catch return;
        const started = watch.started.load(.acquire);
        if (started == 0) continue;
        const now: i64 = @intCast(std.Io.Clock.awake.now(io).nanoseconds);
        if (now - started < hang_ns) continue;
        var path_buf: [128]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/tmp/zembed-shell-fuzz-hang-{s}", .{
            watch.name,
        }) catch unreachable;
        std.Io.Dir.cwd().writeFile(io, .{
            .sub_path = path,
            .data = watch.input[0..watch.len],
        }) catch {};
        std.debug.panic("input ran past {d} s, saved to {s}", .{ @divTrunc(hang_ns, std.time.ns_per_s), path });
    }
}

/// Splits an input into its three parts.
fn parts(input: Bytes) [3]Bytes {
    assert(input.len <= max_input);
    var out: [3]Bytes = .{ "", "", "" };
    var it = std.mem.splitScalar(u8, input, 0);
    for (&out) |*p| p.* = it.next() orelse break;
    // A NUL past the third part stays in the last.
    if (it.next() != null) out[2] = input[@intFromPtr(out[2].ptr) - @intFromPtr(input.ptr) ..];
    return out;
}

fn seed(volume: *files.Volume, path: Bytes, data: Bytes) !void {
    assert(path[0] == '/');
    assert(data.len <= max_input or path.len > 0);
    _ = try volume.apply(access, .{ .op = .seed, .path = path, .a = data });
}

/// Writes a file whether or not it exists.
fn replace(volume: *files.Volume, path: Bytes, data: Bytes) !void {
    assert(path[0] == '/');
    _ = try volume.apply(access, .{ .op = .upsert, .path = path, .a = data });
}

/// Picks the tool the first line names, or the first tool, and returns the rest of `p`.
const Choice = struct { tool: Tool, args: Bytes };

fn pick(target: Target, p: Bytes) Choice {
    assert(target.tools.len > 0);
    const end = std.mem.findScalar(u8, p, '\n') orelse p.len;
    const rest = if (end < p.len) p[end + 1 ..] else "";
    for (target.tools) |t| {
        if (std.mem.eql(u8, t.name, p[0..end])) return .{ .tool = t, .args = rest };
    }
    return .{ .tool = target.tools[0], .args = rest };
}

/// Whether an argument sets the tool's silent option, alone or in a group of short options.
fn silenced(c: Choice) bool {
    if (c.tool.silent == 0) return false;
    var it = std.mem.splitScalar(u8, c.args, '\n');
    while (it.next()) |arg| {
        if (arg.len < 2 or arg[0] != '-') continue;
        if (arg[1] == '-') {
            if (std.mem.startsWith(u8, arg, "--s") or std.mem.startsWith(u8, arg, "--q") or
                std.mem.startsWith(u8, arg, "--no-m") or std.mem.startsWith(u8, arg, "--f")) return true;
            continue;
        }
        if (std.mem.findScalar(u8, arg[1..], c.tool.silent) != null) return true;
    }
    return false;
}

/// Checks that every entry under `/work` that a directory lists still answers `lstat`, and
/// every directory `list`, so a run leaves no dangling name.
fn walk(volume: *files.Volume, gpa: std.mem.Allocator) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var pending: std.ArrayList(Bytes) = .empty;
    try pending.append(arena, "/work");
    var seen: u32 = 0;
    while (pending.pop()) |dir| {
        const reply = volume.apply(access, .{ .op = .list, .path = dir }) catch |e| switch (e) {
            error.Denied => continue,
            else => {
                std.debug.print("list {s}: {t}\n", .{ dir, e });
                return e;
            },
        };
        if (reply.count == 0) continue;
        var names = std.mem.splitScalar(u8, try arena.dupe(u8, reply.data), 0);
        while (names.next()) |name| {
            seen += 1;
            if (seen > 100_000) return error.TooManyEntries;
            const full = try arena.print("{s}/{s}", .{ dir, name });
            const lst = volume.apply(access, .{ .op = .lstat, .path = full }) catch |e| {
                std.debug.print("lstat {s} after list: {t}\n", .{ full, e });
                return e;
            };
            if (lst.meta.mode & files.mode_type == files.mode_directory) try pending.append(arena, full);
        }
    }
}

fn runOne(target: *const Target, smith: *testing.Smith) anyerror!void { // tidy: vtable
    const gpa = testing.allocator;
    var buf: [max_input]u8 = undefined;
    const len = smith.slice(&buf);
    const input = buf[0..len];
    @memcpy(watch.input[0..len], input);
    watch.len = len;
    watch.name = target.name;
    watch.started.store(@intCast(std.Io.Clock.awake.now(testing.io).nanoseconds), .release);
    defer watch.started.store(0, .release);

    const p = parts(input);
    var volume = files.Volume.init(gpa);
    defer volume.deinit();
    volume.now = 1_767_225_600 * std.time.ns_per_s;
    _ = try volume.apply(access, .{ .op = .mkdir, .path = "/work/tmp", .whole = true });
    for (tree) |f| try seed(&volume, f.path, f.data);
    const choice: ?Choice = if (target.tools.len > 0) pick(target.*, p[0]) else null;
    try seed(&volume, "/work/p", if (choice) |c| c.args else p[0]);
    try seed(&volume, "/work/in", p[1]);
    try seed(&volume, "/work/b", p[2]);
    if (std.mem.eql(u8, target.name, "git")) try gitRepo(&volume, gpa, p);

    var script_buf: [256]u8 = undefined;
    const argv: []const Bytes = argv: {
        if (std.mem.eql(u8, target.name, "script")) break :argv &.{ "-c", p[0] };
        if (std.mem.eql(u8, target.name, "parse")) break :argv &.{ "-n", "-c", p[0] };
        if (choice) |c| {
            const script = try std.fmt.bufPrint(&script_buf,
                \\mapfile -t a < /work/p; cd {s} && {s} "${{a[@]}}" < /work/in
            , .{ target.dir, c.tool.name });
            break :argv &.{ "-c", script };
        }
        break :argv &.{ "-c", target.script };
    };
    var result = shell.process(gpa, .{
        .argv = argv,
        .name = "bash",
        .stdin = p[1],
        .env = &env,
        .tree = &volume,
        .access = access,
        .tmp = "/work/tmp",
        .fuel = fuel,
        .memory = memory,
    }) catch |e| switch (e) {
        error.OutOfMemory, error.Limit => return,
    };
    defer result.deinit();
    try testing.expect(result.stdout.len + result.stderr.len <= memory);
    if (choice) |c| {
        const status = result.exit_code;
        // The shell's own trouble, such as a spent budget, ends with 2 and a message.
        // A refusal of arguments the shell does not implement also ends with 2 and a message.
        const spent = std.mem.find(u8, result.stderr, "resource limit reached") != null or
            std.mem.find(u8, result.stderr, "out of memory") != null or
            std.mem.find(u8, result.stderr, "unsupported arguments") != null;
        if (!spent) {
            if (c.tool.ok.len > 0 and std.mem.findScalar(u8, c.tool.ok, status) == null) {
                std.debug.print("{s} exited {d}: {s}\n", .{ c.tool.name, status, result.stderr });
                return error.UndocumentedStatus;
            }
            const trouble = std.mem.findScalar(u8, c.tool.trouble, status) != null;
            if (trouble and result.stderr.len == 0 and !silenced(c)) {
                std.debug.print("{s} exited {d} with no message\n", .{ c.tool.name, status });
                return error.SilentTrouble;
            }
            try testing.expectEqual(@as(u8, 0), result.signal);
        }
    }
    try walk(&volume, gpa);
}

/// Writes a repository with one commit, then replaces one of its files with the input's
/// second part. The first line of `/work/b` names the file: an object it replaces with the
/// part deflated (so the parse goes past zlib), or the index, whose checksum it recomputes.
fn gitRepo(volume: *files.Volume, gpa: std.mem.Allocator, p: [3]Bytes) !void {
    var made = try shell.process(gpa, .{
        .argv = &.{
            "-c",
            \\mkdir -p /work/r && cd /work/r && git init -q && git config user.name fuzz && git config user.email fuzz@example.com &&
            \\printf 'one\ntwo\n' > f &&
            \\mkdir s && echo x > s/g && git add . && git commit -qm first &&
            \\echo three >> f && git add f && git commit -qm second && echo four >> f
        },
        .name = "bash",
        .env = &env,
        .tree = volume,
        .access = access,
        .fuel = fuel,
        .memory = memory,
    });
    defer made.deinit();
    if (made.exit_code != 0) {
        std.debug.print("{s}", .{made.stderr});
        return error.RepositorySetup;
    }
    const end = std.mem.findScalar(u8, p[2], '\n') orelse p[2].len;
    const which = p[2][0..end];
    if (which.len == 0) return;
    const data = p[1];
    if (std.mem.eql(u8, which, "index")) {
        var with_sum = try gpa.alloc(u8, data.len + 20);
        defer gpa.free(with_sum);
        @memcpy(with_sum[0..data.len], data);
        std.crypto.hash.Sha1.hash(data, with_sum[data.len..][0..20], .{});
        try replace(volume, "/work/r/.git/index", with_sum);
        return;
    }
    if (std.mem.startsWith(u8, which, "objects/")) {
        // Replace the object named by the rest of the line, or the newest commit.
        const head_ref = try volume.apply(access, .{ .op = .read, .path = "/work/r/.git/HEAD", .end = std.math.maxInt(u32) });
        const ref = std.mem.trim(u8, head_ref.data["ref: ".len..], "\n");
        var ref_buf: [128]u8 = undefined;
        const ref_path = try std.fmt.bufPrint(&ref_buf, "/work/r/.git/{s}", .{ref});
        const reply = try volume.apply(access, .{ .op = .read, .path = ref_path, .end = std.math.maxInt(u32) });
        const head = std.mem.trimEnd(u8, reply.data, "\n");
        const hex = if (which.len >= 8 + 40) which[8..][0..40] else head;
        if (hex.len != 40) return;
        var path_buf: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&path_buf, "/work/r/.git/objects/{s}/{s}", .{ hex[0..2], hex[2..] });
        var out: std.Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        var raw = try std.compress.flate.Compress.Raw.init(&out.writer, &.{}, .zlib);
        try raw.writer.writeAll(data);
        try raw.writer.flush();
        try raw.finish();
        // A name whose directory the repository lacks replaces nothing.
        replace(volume, path, out.written()) catch {};
        return;
    }
    var path_buf: [256]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "/work/r/.git/{s}", .{which}) catch return;
    replace(volume, path, data) catch {};
}

/// Encodes each corpus entry as `Smith.slice` reads it: a little-endian length, then bytes.
/// The entries live for the whole test binary.
fn corpus(arena: std.mem.Allocator, text: Bytes) ![]const Bytes {
    var list: std.ArrayList(Bytes) = .empty;
    var it = std.mem.splitSequence(u8, text, "\n%%\n");
    while (it.next()) |entry| {
        var joined: std.ArrayList(u8) = .empty;
        try joined.appendNTimes(arena, 0, 4);
        var parts_it = std.mem.splitSequence(u8, entry, "\n--\n");
        var first = true;
        while (parts_it.next()) |part| {
            if (!first) try joined.append(arena, 0);
            try joined.appendSlice(arena, part);
            first = false;
        }
        const n: u32 = @intCast(@min(joined.items.len - 4, max_input));
        std.mem.writeInt(u32, joined.items[0..4], n, .little);
        try list.append(arena, joined.items[0 .. 4 + n]);
    }
    return list.items;
}

fn run(comptime name: Bytes) !void {
    const target = comptime for (&targets) |*t| {
        if (std.mem.eql(u8, t.name, name)) break t;
    } else unreachable;
    if (!watch.running) {
        watch.running = true;
        const thread = try std.Thread.spawn(.{}, watchdog, .{});
        thread.detach();
    }
    var arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena.deinit();
    try testing.fuzz(target, runOne, .{ .corpus = try corpus(arena.allocator(), target.corpus) });
}

test "fuzz: script" {
    try run("script");
}
test "fuzz: parse" {
    try run("parse");
}
test "fuzz: awk" {
    try run("awk");
}
test "fuzz: sed" {
    try run("sed");
}
test "fuzz: jq" {
    try run("jq");
}
test "fuzz: regex" {
    try run("regex");
}
test "fuzz: glob" {
    try run("glob");
}
test "fuzz: arith" {
    try run("arith");
}
test "fuzz: printf" {
    try run("printf");
}
test "fuzz: find" {
    try run("find");
}
test "fuzz: date" {
    try run("date");
}
test "fuzz: text" {
    try run("text");
}
test "fuzz: binary" {
    try run("binary");
}
test "fuzz: compare" {
    try run("compare");
}
test "fuzz: scalar" {
    try run("scalar");
}
test "fuzz: files" {
    try run("files");
}
test "fuzz: git" {
    try run("git");
}
