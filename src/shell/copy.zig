//! `cp` and `mv` as GNU coreutils 9.4 behaves, over the volume's files, modes, times and
//! links. GNU coreutils manual, "cp invocation" and "mv invocation". `cp -c` copies, as
//! BSD's clone option does where psh's D016 picks BSD.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Bytes = []const u8;
const files = @import("files");
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const meta = @import("meta.zig");
const Shell = interp.Shell;
const Error = interp.Error;

/// The most entries one recursive copy visits.
const max_entries = 1 << 20;

const Options = struct {
    recursive: bool = false,
    preserve: bool = false,
    no_clobber: bool = false,
    verbose: bool = false,
    update: bool = false,
    /// Copy links as links (`-P`, `-d`, `-a`, and `-R` without `-L`).
    links: ?bool = null,
    follow: bool = false,
    hard: bool = false,
    soft: bool = false,
    parents: bool = false,
    backup: bool = false,
    no_dir: bool = false,
    dir: ?Bytes = null,
};

fn eql(x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.eql(u8, x, y);
}

fn fail(sh: *Shell, name: Bytes, comptime fmt: Bytes, args: anytype) u8 {
    assert(name.len > 0);
    const text = sh.alloc().print(fmt, args) catch return 1;
    sh.print(2, "{s}: {s}\n", .{ name, text }) catch {};
    assert(sh.frames.items.len <= interp.max_frames);
    return 1;
}

fn usage(sh: *Shell, name: Bytes, comptime fmt: Bytes, args: anytype) u8 {
    assert(name.len > 0);
    _ = fail(sh, name, fmt, args);
    sh.print(2, "Try '{s} --help' for more information.\n", .{name}) catch {};
    assert(sh.frames.items.len <= interp.max_frames);
    return 1;
}

/// Reads the options both commands share. Returns the operands, or null after a usage error.
fn parse(sh: *Shell, name: Bytes, argv: []const Bytes, o: *Options) Error!?[]const Bytes {
    assert(argv.len > 0);
    const a = sh.alloc();
    var words: std.ArrayList(Bytes) = .empty;
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (arg.len < 2 or arg[0] != '-') {
            try words.append(a, arg);
        } else if (std.mem.startsWith(u8, arg, "--target-directory=")) {
            o.dir = arg[19..];
        } else if (eql(arg, "--parents")) {
            o.parents = true;
        } else if (eql(arg, "--recursive")) {
            o.recursive = true;
        } else if (eql(arg, "--verbose")) {
            o.verbose = true;
        } else if (eql(arg, "--no-clobber")) {
            o.no_clobber = true;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            continue;
        } else for (arg[1..], 1..) |c, k| {
            if (c == 't') {
                o.dir = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
                    i += 1;
                    if (i >= argv.len) {
                        _ = usage(sh, name, "option requires an argument -- 't'", .{});
                        return null;
                    }
                    break :blk argv[i];
                };
                break;
            }
            if (!try flag(sh, name, o, c)) return null;
        }
    }
    assert(words.items.len < argv.len);
    return words.items;
}

fn flag(sh: *Shell, name: Bytes, o: *Options, c: u8) Error!bool {
    assert(name.len > 0);
    const is_cp = eql(name, "cp");
    switch (c) {
        'r', 'R' => o.recursive = true,
        'p' => o.preserve = true,
        'a' => {
            o.recursive = true;
            o.preserve = true;
            o.links = true;
        },
        'n' => o.no_clobber = true,
        'f', 'i', 'c' => o.no_clobber = if (c == 'f') false else o.no_clobber,
        'v' => o.verbose = true,
        'u' => o.update = true,
        'P', 'd' => o.links = true,
        'L' => o.follow = true,
        'H' => {},
        'l' => if (is_cp) {
            o.hard = true;
        } else {
            _ = usage(sh, name, "invalid option -- 'l'", .{});
            return false;
        },
        's' => o.soft = true,
        'b' => o.backup = true,
        'T' => o.no_dir = true,
        else => {
            _ = usage(sh, name, "invalid option -- '{c}'", .{c});
            return false;
        },
    }
    assert(is_cp or !o.hard);
    return true;
}

/// Pairs each source with its destination: into a directory, or the one named.
fn plan(sh: *Shell, name: Bytes, o: *const Options, w: []const Bytes) Error!?[]const [2]Bytes {
    assert(w.len <= max_len);
    const a = sh.alloc();
    var out: std.ArrayList([2]Bytes) = .empty;
    if (o.dir) |d| {
        if (w.len == 0) return missing(sh, name);
        for (w) |s| try out.append(a, .{ s, try into(sh, d, s, o.parents) });
        return out.items;
    }
    if (w.len == 0) return missing(sh, name);
    if (w.len == 1) {
        _ = usage(sh, name, "missing destination file operand after '{s}'", .{w[0]});
        return null;
    }
    const last = w[w.len - 1];
    const is_dir = !o.no_dir and sh.isDir(a, last);
    if (!is_dir and (w.len > 2 or o.parents)) {
        _ = fail(sh, name, "target '{s}': Not a directory", .{last});
        return null;
    }
    for (w[0 .. w.len - 1]) |s| {
        try out.append(a, .{ s, if (is_dir) try into(sh, last, s, o.parents) else last });
    }
    assert(out.items.len == w.len - 1);
    return out.items;
}

fn missing(sh: *Shell, name: Bytes) ?[]const [2]Bytes {
    assert(name.len > 0);
    _ = usage(sh, name, "missing file operand", .{});
    assert(sh.frames.items.len <= interp.max_frames);
    return null;
}

fn into(sh: *Shell, dir: Bytes, src: Bytes, parents: bool) Error!Bytes {
    assert(dir.len <= max_len);
    const base = std.mem.trimEnd(u8, dir, "/");
    const tail = if (parents) std.mem.trimStart(u8, src, "/") else std.fs.path.basename(src);
    assert(tail.len <= src.len);
    return sh.alloc().print("{s}/{s}", .{ base, tail });
}

/// `cp [-RpaPLdnfuvlsT] [-t DIR] [--parents] SOURCE... DEST`.
pub fn cp(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{};
    const w = (try parse(sh, "cp", argv, &o)) orelse return 1;
    const pairs = (try plan(sh, "cp", &o, w)) orelse return 1;
    var status: u8 = 0;
    for (pairs) |p| status |= try copyOne(sh, &o, p[0], p[1]);
    return status;
}

fn copyOne(sh: *Shell, o: *const Options, src: Bytes, dest: Bytes) Error!u8 {
    assert(src.len <= max_len);
    assert(dest.len <= max_len);
    const a = sh.alloc();
    if (sh.openFd(src) != null or sh.openFd(dest) != null) return copyDevice(sh, src, dest);
    const st = sh.stat(a, src) orelse if (sh.lstat(a, src)) |l| l else return fail(
        sh,
        "cp",
        "cannot stat '{s}': No such file or directory",
        .{src},
    );
    if (st.whole and !o.recursive)
        return fail(sh, "cp", "-r not specified; omitting directory '{s}'", .{src});
    const from = try sh.resolve(a, src);
    const to = try sh.resolve(a, dest);
    if (eql(from, to)) return fail(sh, "cp", "'{s}' and '{s}' are the same file", .{ src, dest });
    if (st.whole and std.mem.startsWith(
        u8,
        to,
        from,
    ) and to.len > from.len and to[from.len] == '/') {
        // GNU makes the destination before it finds the loop.
        _ = builtins.volumeOp(sh, .{ .op = .mkdir, .path = dest }) catch {};
        return fail(sh, "cp", "cannot copy a directory, '{s}', into itself, '{s}'", .{ src, dest });
    }
    if (o.parents) if (std.fs.path.dirname(dest)) |d| {
        _ = builtins.volumeOp(sh, .{ .op = .mkdir, .path = d, .whole = true }) catch {};
    };
    if (!st.whole) return copyEntry(sh, o, src, dest, .{ .top = true });
    return copyTree(sh, o, src, dest);
}

/// Copies the bytes a descriptor's path reads, or writes them to one, as cp opens
/// `/dev/fd/N` like any file.
fn copyDevice(sh: *Shell, src: Bytes, dest: Bytes) Error!u8 {
    assert(src.len <= max_len);
    assert(dest.len <= max_len);
    const data = sh.readPath(sh.alloc(), src) catch |e| {
        if (e == error.OutOfMemory or e == error.Limit) return e;
        return fail(sh, "cp", "cannot stat '{s}': No such file or directory", .{src});
    };
    sh.writePath(dest, data, false) catch |e| {
        if (e == error.OutOfMemory or e == error.Limit) return e;
        return fail(sh, "cp", "cannot create regular file '{s}': {s}", .{ dest, meta.reason(e) });
    };
    return 0;
}

/// Copies a tree: directories first, then their entries, in name order.
fn copyTree(sh: *Shell, o: *const Options, src: Bytes, dest: Bytes) Error!u8 {
    assert(src.len <= max_len);
    assert(dest.len <= max_len);
    const a = sh.alloc();
    var stack: std.ArrayList([2]Bytes) = .empty;
    try stack.append(a, .{ std.mem.trimEnd(u8, src, "/"), dest });
    var status: u8 = 0;
    var count: u32 = 0;
    while (stack.pop()) |p| : (count += 1) {
        if (count >= max_entries) return error.Limit;
        const top = count == 0;
        const l = sh.lstat(a, p[0]) orelse continue;
        const link = meta.isLink(l.meta.mode) and !o.follow and !top;
        // A stat follows only a link, so an entry that is not one keeps its lstat, except
        // the directory that stands for /tmp, whose stat adds the sticky bit.
        const tmp = sh.tmp.len > 0 and eql(try sh.resolve(a, p[0]), sh.tmp);
        const followed: ??files.Reply = if (link)
            null
        else if (!meta.isLink(l.meta.mode) and !tmp) l else sh.stat(a, p[0]);
        const st = (followed orelse null) orelse l;
        if (!st.whole or link) {
            const known: Known = .{ .top = top, .lstat = l, .stat = followed };
            status |= try copyEntry(sh, o, p[0], p[1], known);
            continue;
        }
        if (!sh.isDir(a, p[1])) {
            _ = builtins.volumeOp(sh, .{ .op = .mkdir, .path = p[1] }) catch |e| {
                status |= fail(
                    sh,
                    "cp",
                    "cannot create directory '{s}': {s}",
                    .{ p[1], meta.reason(e) },
                );
                continue;
            };
            try setMode(sh, o, p[1], st.meta, 0o777);
        }
        if (o.verbose) try sh.print(1, "'{s}' -> '{s}'\n", .{ p[0], p[1] });
        const names = try sh.listDir(a, p[0]);
        var k = names.len;
        while (k > 0) {
            k -= 1;
            const s = try a.print("{s}/{s}", .{ p[0], names[k] });
            try stack.append(a, .{ s, try a.print("{s}/{s}", .{ p[1], names[k] }) });
        }
    }
    return status;
}

/// A new entry takes the source's mode less the umask, or exactly with `-p`.
fn setMode(sh: *Shell, o: *const Options, path: Bytes, m: files.Meta, base: u32) Error!void {
    assert(path.len <= max_len);
    assert(base <= 0o777);
    const mode = if (o.preserve) m.mode & 0o7777 else m.mode & base & ~sh.env.umask;
    _ = try builtins.volumeOp(sh, .{ .op = .chmod, .path = path, .start = mode });
    if (o.preserve) _ = try builtins.volumeOp(sh, .{
        .op = .utimes,
        .path = path,
        .atime = m.atime,
        .mtime = m.mtime,
    });
}

/// What a tree walk already read about an entry, so its copy asks the volume once.
const Known = struct {
    /// Whether the entry is an operand rather than a file inside a tree.
    top: bool,
    /// The entry's lstat, or null to read it.
    lstat: ?files.Reply = null,
    /// The entry's stat, which is null when it fails, or null to read it.
    stat: ??files.Reply = null,
};

/// Copies one file or link. A link stays a link with `-P`, `-d`, `-a` or inside `-R`.
fn copyEntry(sh: *Shell, o: *const Options, src: Bytes, dest: Bytes, known: Known) Error!u8 {
    assert(src.len <= max_len);
    assert(dest.len <= max_len);
    assert(known.lstat != null or known.stat == null);
    const a = sh.alloc();
    const top = known.top;
    const l = known.lstat orelse sh.lstat(a, src) orelse return fail(
        sh,
        "cp",
        "cannot stat '{s}': No such file or directory",
        .{src},
    );
    const keep_link = meta.isLink(l.meta.mode) and !o.follow and
        (o.links orelse (o.recursive and !top));
    const old = sh.lstat(a, dest);
    if (old != null and o.no_clobber) return 0;
    if (old) |d| if (o.update and d.meta.mtime >= l.meta.mtime) return 0;
    if (o.verbose) try sh.print(1, "'{s}' -> '{s}'\n", .{ src, dest });
    if (keep_link or o.soft or o.hard) {
        if (old != null) _ = builtins.volumeOp(sh, .{ .op = .remove, .path = dest }) catch {};
        const r: files.Request = if (keep_link) blk: {
            const t = try builtins.volumeOp(sh, .{ .op = .readlink, .path = src });
            break :blk .{ .op = .symlink, .path = dest, .a = try a.dupe(u8, t.data) };
        } else if (o.soft)
            .{ .op = .symlink, .path = dest, .a = src }
        else
            .{ .op = .link, .path = try sh.resolve(a, src), .a = try sh.resolve(a, dest) };
        _ = builtins.volumeOp(sh, r) catch |e| return fail(
            sh,
            "cp",
            "cannot create '{s}': {s}",
            .{ dest, meta.reason(e) },
        );
        return 0;
    }
    const st = (known.stat orelse sh.stat(a, src)) orelse return fail(
        sh,
        "cp",
        "cannot stat '{s}': No such file or directory",
        .{src},
    );
    const data = try sh.readFile(a, src);
    if (old != null and old.?.meta.mode & 0o200 == 0)
        _ = builtins.volumeOp(sh, .{ .op = .remove, .path = dest }) catch {};
    const exists = old != null and old.?.meta.mode & 0o200 != 0;
    _ = sh.fileOp(.put, dest, data) catch |e|
        return fail(sh, "cp", "cannot create regular file '{s}': {s}", .{ dest, meta.reason(e) });
    if (!exists or o.preserve) try setMode(sh, o, dest, st.meta, 0o777);
    return 0;
}

/// `mv [-nfvubT] [-t DIR] SOURCE... DEST`.
pub fn mv(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{};
    const w = (try parse(sh, "mv", argv, &o)) orelse return 1;
    const pairs = (try plan(sh, "mv", &o, w)) orelse return 1;
    var status: u8 = 0;
    for (pairs) |p| status |= try moveOne(sh, &o, p[0], p[1]);
    return status;
}

fn moveOne(sh: *Shell, o: *const Options, src: Bytes, dest: Bytes) Error!u8 {
    assert(src.len <= max_len);
    const a = sh.alloc();
    const l = sh.lstat(a, src) orelse return fail(
        sh,
        "mv",
        "cannot stat '{s}': No such file or directory",
        .{src},
    );
    const from = try sh.resolve(a, src);
    const to = try sh.resolve(a, dest);
    if (eql(from, to)) return fail(sh, "mv", "'{s}' and '{s}' are the same file", .{ src, dest });
    if (l.whole and std.mem.startsWith(u8, to, from) and to.len > from.len and to[from.len] == '/')
        return fail(
            sh,
            "mv",
            "cannot move '{s}' to a subdirectory of itself, '{s}'",
            .{ src, dest },
        );
    if (sh.lstat(a, dest)) |d| {
        if (o.no_clobber) return 0;
        if (o.update and d.meta.mtime >= l.meta.mtime) return 0;
        if (l.whole and !d.whole)
            return fail(
                sh,
                "mv",
                "cannot overwrite non-directory '{s}' with directory '{s}'",
                .{ dest, src },
            );
        if (!l.whole and d.whole)
            return fail(
                sh,
                "mv",
                "cannot overwrite directory '{s}' with non-directory '{s}'",
                .{ dest, src },
            );
        if (o.backup) {
            const bak = try a.print("{s}~", .{dest});
            _ = try builtins.volumeOp(sh, .{ .op = .rename, .path = dest, .a = bak });
        } else {
            const start: u32 = if (d.whole) 4 else 0;
            _ = builtins.volumeOp(sh, .{ .op = .remove, .path = dest, .start = start }) catch |e|
                return fail(
                    sh,
                    "mv",
                    "cannot move '{s}' to '{s}': {s}",
                    .{ src, dest, meta.reason(e) },
                );
        }
    }
    _ = builtins.volumeOp(
        sh,
        .{ .op = .rename, .path = src, .a = dest, .whole = true, .start = 2 },
    ) catch |e|
        return fail(sh, "mv", "cannot move '{s}' to '{s}': {s}", .{ src, dest, meta.reason(e) });
    try sh.followRename(try sh.resolve(a, src), try sh.resolve(a, dest));
    if (o.verbose) try sh.print(1, "renamed '{s}' -> '{s}'\n", .{ src, dest });
    assert(from.len > 0);
    return 0;
}
