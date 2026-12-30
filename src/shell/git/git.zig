//! The `git` command: the subset of git 2.47 that coding agents run, on a real `.git`
//! layout whose objects carry the names git gives them. Global options are `-C`, `-c`,
//! `-P` and `--no-pager` (git.c `handle_options`). Messages follow git's own text.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const interp = @import("../interp.zig");
const repo_mod = @import("repo.zig");
const object = @import("object.zig");
const cmds = @import("cmds.zig");
const history = @import("history.zig");
const changes = @import("changes.zig");
const Shell = interp.Shell;
pub const Repo = repo_mod.Repo;
pub const Error = repo_mod.Error;

/// A run of one git command: the shell, its scratch, and its global options.
pub const Ctx = struct {
    sh: *Shell,
    a: Allocator,
    /// The working directory, absolute, after `-C`.
    cwd: Bytes,
    overrides: std.ArrayList([2]Bytes) = .empty,

    pub fn out(c: *Ctx, comptime fmt: []const u8, args: anytype) Error!void {
        assert(c.cwd.len > 0);
        assert(c.cwd[0] == '/');
        try c.sh.write(1, try c.a.print(fmt, args));
    }

    pub fn write(c: *Ctx, bytes: Bytes) Error!void {
        assert(c.cwd.len > 0);
        assert(bytes.len <= max_len);
        try c.sh.write(1, bytes);
    }

    pub fn err(c: *Ctx, comptime fmt: []const u8, args: anytype) void {
        assert(c.cwd.len > 0);
        assert(c.cwd[0] == '/');
        const text = c.a.print(fmt, args) catch return;
        c.sh.write(2, text) catch {};
    }

    /// Prints `fatal: MESSAGE` and returns git's status for it, 128.
    pub fn fatal(c: *Ctx, comptime fmt: []const u8, args: anytype) u8 {
        assert(c.cwd.len > 0);
        c.err("fatal: " ++ fmt ++ "\n", args);
        assert(c.cwd[0] == '/');
        return 128;
    }

    /// An exported variable of the shell, which a child process would see.
    pub fn env(c: *Ctx, name: Bytes) ?Bytes {
        assert(name.len > 0);
        const v = c.sh.env.vars.get(name) orelse return null;
        if (!v.attrs.exported or v.attrs.unset) return null;
        assert(v.attrs.exported);
        return switch (v.value) {
            .scalar => |s| s,
            else => null,
        };
    }

    /// The repository that holds the working directory, or null outside one.
    pub fn find(c: *Ctx) Error!?Repo {
        assert(c.cwd.len > 0);
        var r = (try repo_mod.discover(c.sh, c.a, c.cwd)) orelse return null;
        r.overrides = c.overrides.items;
        assert(r.git_dir.len > 0);
        return r;
    }

    /// The repository, or git's error outside one.
    pub fn need(c: *Ctx) Error!?Repo {
        assert(c.cwd.len > 0);
        assert(c.cwd[0] == '/');
        if (try c.find()) |r| return r;
        _ = c.fatal("not a git repository (or any of the parent directories): .git", .{});
        return null;
    }

    /// The repository of a command that reads or writes a work tree, or git's error outside a
    /// repository or in a bare one.
    pub fn needWork(c: *Ctx) Error!?Repo {
        assert(c.cwd.len > 0);
        const r = (try c.need()) orelse return null;
        if (r.work != null) return r;
        _ = c.fatal("this operation must be run in a work tree", .{});
        return null;
    }

    /// A path the user typed, made absolute against the working directory.
    pub fn absolute(c: *Ctx, p: Bytes) Error!Bytes {
        assert(p.len <= max_len);
        assert(c.cwd.len > 0);
        return c.sh.resolve(c.a, p);
    }
};

const Command = *const fn (*Ctx, []const Bytes) Error!u8;

const commands = std.StaticStringMap(Command).initComptime(.{
    .{ "init", cmds.init },
    .{ "add", cmds.add },
    .{ "rm", cmds.rm },
    .{ "mv", cmds.mv },
    .{ "commit", cmds.commit },
    .{ "status", changes.status },
    .{ "diff", changes.diff },
    .{ "log", history.log },
    .{ "show", history.show },
    .{ "rev-parse", cmds.revParse },
    .{ "branch", cmds.branch },
    .{ "checkout", cmds.checkout },
    .{ "switch", cmds.switchBranch },
    .{ "restore", cmds.restore },
    .{ "ls-files", changes.lsFiles },
    .{ "grep", changes.grep },
    .{ "stash", cmds.stash },
    .{ "remote", cmds.remote },
    .{ "push", cmds.push },
    .{ "rebase", cmds.rebase },
    .{ "config", cmds.config },
});

/// `git [-C DIR] [-c NAME=VALUE] COMMAND ARGS`. A damaged repository or a missing object
/// ends the command with git's status for a fatal error.
pub fn git(sh: *Shell, argv: []const Bytes) interp.Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    return main(sh, argv) catch |e| switch (e) {
        error.Corrupt => fail(sh, "fatal: bad object\n"),
        error.Missing => fail(sh, "fatal: bad revision\n"),
        else => |rest| rest,
    };
}

fn fail(sh: *Shell, text: Bytes) u8 {
    assert(text.len > 0);
    assert(text[text.len - 1] == '\n');
    sh.write(2, text) catch {};
    return 128;
}

fn main(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var c: Ctx = .{ .sh = sh, .a = sh.alloc(), .cwd = sh.env.cwd };
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "-C") or std.mem.eql(u8, arg, "-c")) {
            if (i + 1 >= argv.len) {
                c.err("error: switch `{c}' requires a value\n", .{arg[1]});
                return 129;
            }
            i += 1;
            if (arg[1] == 'C') {
                c.cwd = try c.absolute(argv[i]);
                if (!sh.isDir(c.a, c.cwd))
                    return c.fatal("cannot change to '{s}': No such file or directory", .{argv[i]});
                continue;
            }
            const eq = std.mem.findScalar(u8, argv[i], '=') orelse argv[i].len;
            const value = if (eq < argv[i].len) argv[i][eq + 1 ..] else "true";
            try c.overrides.append(c.a, .{ argv[i][0..eq], value });
        } else if (std.mem.eql(u8, arg, "--version")) {
            try c.write("git version 2.47.3\n");
            return 0;
        } else if (!std.mem.eql(u8, arg, "-P") and !std.mem.eql(u8, arg, "--no-pager")) {
            c.err("unknown option: {s}\n", .{arg});
            return 129;
        }
    }
    if (i >= argv.len) {
        try c.write("usage: git [-v | --version] [-h | --help] [-C <path>] [-c <name>=<value>]\n");
        return 1;
    }
    const run = commands.get(argv[i]) orelse {
        c.err("git: '{s}' is not a git command. See 'git --help'.\n", .{argv[i]});
        return 1;
    };
    return within(&c, run, argv[i..]);
}

/// Runs a command with the shell's working directory at `-C`'s directory.
fn within(c: *Ctx, run: Command, args: []const Bytes) Error!u8 {
    assert(args.len > 0);
    assert(c.cwd.len > 0);
    const saved = c.sh.env.cwd;
    c.sh.env.cwd = @constCast(c.cwd);
    defer c.sh.env.cwd = saved;
    return run(c, args);
}

/// A person and a time from GIT_AUTHOR_* or GIT_COMMITTER_*, then `user.name` and
/// `user.email`. The shell keeps no clock, so a missing date is the epoch.
pub fn identity(c: *Ctx, r: *const Repo, comptime who: Bytes) ?object.Sign {
    assert(c.cwd.len > 0);
    assert(who.len > 0);
    const name = c.env("GIT_" ++ who ++ "_NAME") orelse r.config("user.name") orelse
        return null;
    const email = c.env("GIT_" ++ who ++ "_EMAIL") orelse r.config("user.email") orelse
        return null;
    var sign: object.Sign = .{ .name = name, .email = email, .time = 0, .offset = 0 };
    if (c.env("GIT_" ++ who ++ "_DATE")) |text| {
        const when = parseDate(text) orelse return null;
        sign.time = when.time;
        sign.offset = when.offset;
    }
    return sign;
}

const When = struct { time: i64, offset: i32 };

/// git's date formats that the cases set: ISO 8601 (`2024-01-01T00:00:00Z`, with a space
/// or an offset), and `@SECONDS` or `SECONDS` with an optional `+HHMM`.
pub fn parseDate(text: Bytes) ?When {
    assert(text.len <= max_len);
    const t = std.mem.trim(u8, text, " ");
    if (t.len == 0) return null;
    assert(t.len > 0);
    const raw = if (t[0] == '@') t[1..] else t;
    const space = std.mem.findScalar(u8, raw, ' ') orelse raw.len;
    const secs = std.fmt.parseInt(i64, raw[0..space], 10) catch return parseIso(t);
    const zone = if (space < raw.len) parseZone(raw[space + 1 ..]) orelse return null else 0;
    return .{ .time = secs, .offset = zone };
}

fn parseIso(t: Bytes) ?When {
    assert(t.len > 0);
    if (t.len < 19) return null;
    assert(t.len >= 19);
    const year = std.fmt.parseInt(i64, t[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, t[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, t[8..10], 10) catch return null;
    const hour = std.fmt.parseInt(i64, t[11..13], 10) catch return null;
    const minute = std.fmt.parseInt(i64, t[14..16], 10) catch return null;
    const second = std.fmt.parseInt(i64, t[17..19], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    const rest = std.mem.trim(u8, t[19..], " ");
    const offset: i32 = if (rest.len == 0 or std.mem.eql(u8, rest, "Z"))
        0
    else
        parseZone(rest) orelse return null;
    const days = daysFromCivil(year, month, day);
    const local = days * 86400 + hour * 3600 + minute * 60 + second;
    return .{ .time = local - @as(i64, offset) * 60, .offset = offset };
}

/// `+HHMM`, `-HHMM` or `+HH:MM`, in minutes east of UTC.
fn parseZone(z: Bytes) ?i32 {
    assert(z.len <= max_len);
    const s = std.mem.trim(u8, z, " ");
    if (s.len < 5 or (s[0] != '+' and s[0] != '-')) return null;
    assert(s.len >= 5);
    const hours = std.fmt.parseInt(i32, s[1..3], 10) catch return null;
    const minutes = std.fmt.parseInt(i32, s[s.len - 2 ..], 10) catch return null;
    const total = hours * 60 + minutes;
    return if (s[0] == '-') -total else total;
}

/// Days from 1970-01-01 to a civil date, Howard Hinnant's `days_from_civil`.
fn daysFromCivil(year: i64, month: u8, day: u8) i64 {
    assert(month >= 1);
    assert(month <= 12);
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = month;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}
