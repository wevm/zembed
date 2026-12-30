//! File metadata commands as GNU coreutils 9.4 behaves: `chmod`, `touch`, `ln`, `readlink`
//! and `realpath`, over the volume's modes, times and links. GNU coreutils manual, "chmod
//! invocation", "touch invocation", "ln invocation", "readlink invocation" and "realpath
//! invocation". Times are UTC, as the shell's clock has no zone.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const files = @import("files");
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const dates = @import("date.zig");
const Shell = interp.Shell;
const Error = interp.Error;

/// The most links a path resolution follows, as Linux allows, then fails with ELOOP.
const max_hops = 40;
/// The most components a path resolution visits, links included.
const max_steps = 4096;
const ns_per_s: i64 = std.time.ns_per_s;

fn eql(x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.eql(u8, x, y);
}

/// Writes `NAME: MESSAGE` to standard error and returns `status`.
pub fn fail(sh: *Shell, name: Bytes, status: u8, comptime fmt: Bytes, args: anytype) u8 {
    assert(name.len > 0);
    assert(status > 0);
    const text = sh.alloc().print(fmt, args) catch return status;
    sh.print(2, "{s}: {s}\n", .{ name, text }) catch {};
    return status;
}

/// Reports a usage error with GNU's pointer to `--help`.
pub fn usage(sh: *Shell, name: Bytes, comptime fmt: Bytes, args: anytype) u8 {
    assert(name.len > 0);
    _ = fail(sh, name, 1, fmt, args);
    sh.print(2, "Try '{s} --help' for more information.\n", .{name}) catch {};
    assert(sh.frames.items.len <= interp.max_frames);
    return 1;
}

/// The text of a volume error, as `strerror` words it.
pub fn reason(err: Error) Bytes {
    assert(@intFromError(err) != 0);
    return switch (err) {
        error.NotFound => "No such file or directory",
        error.IsDirectory => "Is a directory",
        error.NotDirectory => "Not a directory",
        error.Exists => "File exists",
        error.NotEmpty => "Directory not empty",
        error.Denied => "Permission denied",
        error.Loop => "Too many levels of symbolic links",
        error.InvalidPath => "Invalid argument",
        error.CrossDevice => "Invalid cross-device link",
        error.Busy => "Device or resource busy",
        else => "Input/output error",
    };
}

/// `ls -l`'s ten mode characters: the type, then three triplets with the special bits.
pub fn modeString(mode: u32) [10]u8 {
    assert(mode <= std.math.maxInt(u32));
    var out: [10]u8 = "?rwxrwxrwx".*;
    out[0] = switch (mode & files.mode_type) {
        files.mode_directory => 'd',
        files.mode_link => 'l',
        files.mode_file => '-',
        0o010000 => 'p',
        0o020000 => 'c',
        0o060000 => 'b',
        0o140000 => 's',
        else => '?',
    };
    for (0..9) |k| if (mode & (@as(u32, 0o400) >> @intCast(k)) == 0) {
        out[k + 1] = '-';
    };
    const specials = [_]struct { bit: u32, at: u8, lower: u8, upper: u8 }{
        .{ .bit = 0o4000, .at = 3, .lower = 's', .upper = 'S' },
        .{ .bit = 0o2000, .at = 6, .lower = 's', .upper = 'S' },
        .{ .bit = 0o1000, .at = 9, .lower = 't', .upper = 'T' },
    };
    for (specials) |s| if (mode & s.bit != 0) {
        out[s.at] = if (out[s.at] == 'x') s.lower else s.upper;
    };
    assert(out[0] != 0);
    return out;
}

/// Applies an octal or symbolic mode to `old`, as chmod reads it. Null for a bad mode.
pub fn parseMode(text: Bytes, old: u32, umask: u32, dir: bool) ?u32 {
    assert(text.len <= max_len);
    assert(umask <= 0o7777);
    if (text.len == 0) return null;
    if (std.ascii.isDigit(text[0])) {
        if (text.len > 4) return null;
        const v = std.fmt.parseInt(u32, text, 8) catch return null;
        return v & 0o7777;
    }
    var cur = old & 0o7777;
    var clauses = std.mem.splitScalar(u8, text, ',');
    while (clauses.next()) |clause| cur = applyClause(clause, cur, umask, dir) orelse return null;
    assert(cur <= 0o7777);
    return cur;
}

fn applyClause(clause: Bytes, start: u32, umask: u32, dir: bool) ?u32 {
    assert(clause.len <= max_len);
    assert(start <= 0o7777);
    var who: u32 = 0;
    var i: u32 = 0;
    while (i < clause.len) : (i += 1) switch (clause[i]) {
        'u' => who |= 0o4700,
        'g' => who |= 0o2070,
        'o' => who |= 0o1007,
        'a' => who |= 0o7777,
        else => break,
    };
    if (i >= clause.len) return null;
    var cur = start;
    while (i < clause.len) {
        const op = clause[i];
        if (op != '+' and op != '-' and op != '=') return null;
        i += 1;
        const begin = i;
        while (i < clause.len and std.mem.findScalar(u8, "+-=", clause[i]) == null) i += 1;
        const perm = permBits(clause[begin..i], cur, start, dir) orelse return null;
        const mask = if (who == 0) 0o7777 & ~umask else who;
        const v = perm & mask & (if (who == 0) @as(u32, 0o7777) else who | 0o7000);
        switch (op) {
            '+' => cur |= v,
            '-' => cur &= ~v,
            else => cur = (cur & ~(if (who == 0) @as(u32, 0o7777) else who)) | v,
        }
    }
    assert(cur <= 0o7777);
    return cur;
}

/// The bits a run of permission letters names, or a copy of one class's bits.
fn permBits(letters: Bytes, cur: u32, start: u32, dir: bool) ?u32 {
    assert(letters.len <= max_len);
    assert(cur <= 0o7777);
    if (letters.len == 1 and std.mem.findScalar(u8, "ugo", letters[0]) != null) {
        const shift: u5 = switch (letters[0]) {
            'u' => 6,
            'g' => 3,
            else => 0,
        };
        const bits = (cur >> shift) & 7;
        return bits * 0o111;
    }
    var v: u32 = 0;
    for (letters) |c| switch (c) {
        'r' => v |= 0o444,
        'w' => v |= 0o222,
        'x' => v |= 0o111,
        'X' => if (dir or start & 0o111 != 0) {
            v |= 0o111;
        },
        's' => v |= 0o6000,
        't' => v |= 0o1000,
        else => return null,
    };
    return v;
}

/// Whether an argument that starts with `-` is a mode, as `chmod -x f` reads it.
fn modeLike(arg: Bytes) bool {
    assert(arg.len > 0);
    assert(arg.len <= max_len);
    if (arg[0] != '-' or arg.len < 2) return false;
    for (arg[1..]) |c| if (std.mem.findScalar(u8, "rwxXstugo,+-=", c) == null) return false;
    return true;
}

const ChmodOptions = struct {
    recursive: bool = false,
    verbose: bool = false,
    changes: bool = false,
    quiet: bool = false,
    reference: ?Bytes = null,
};

/// `chmod [-Rvcf] [--reference=F] MODE FILE...`.
pub fn chmod(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var o: ChmodOptions = .{};
    var words: std.ArrayList(Bytes) = .empty;
    var done = false;
    for (argv[1..]) |arg| {
        if (done or arg.len < 2 or arg[0] != '-' or modeLike(arg)) {
            try words.append(a, arg);
        } else if (eql(arg, "--")) {
            done = true;
        } else if (std.mem.startsWith(u8, arg, "--reference=")) {
            o.reference = arg[12..];
        } else if (eql(arg, "--recursive")) {
            o.recursive = true;
        } else if (eql(arg, "--verbose")) {
            o.verbose = true;
        } else if (eql(arg, "--changes")) {
            o.changes = true;
        } else if (eql(arg, "--silent") or eql(arg, "--quiet")) {
            o.quiet = true;
        } else for (arg[1..]) |c| switch (c) {
            'R' => o.recursive = true,
            'v' => o.verbose = true,
            'c' => o.changes = true,
            'f' => o.quiet = true,
            else => return usage(sh, "chmod", "invalid option -- '{c}'", .{c}),
        };
    }
    const w = words.items;
    if (w.len == 0) return usage(sh, "chmod", "missing operand", .{});
    var mode_text: ?Bytes = null;
    var paths = w;
    if (o.reference) |ref| {
        const st = sh.stat(a, ref) orelse return fail(
            sh,
            "chmod",
            1,
            "failed to get attributes of '{s}': No such file or directory",
            .{ref},
        );
        mode_text = try a.print("{o}", .{st.meta.mode & 0o7777});
    } else {
        mode_text = w[0];
        paths = w[1..];
        if (paths.len == 0) return usage(
            sh,
            "chmod",
            "missing operand after \u{2018}{s}\u{2019}",
            .{w[0]},
        );
        if (parseMode(w[0], 0o644, sh.env.umask, false) == null)
            return usage(sh, "chmod", "invalid mode: \u{2018}{s}\u{2019}", .{w[0]});
    }
    var status: u8 = 0;
    for (paths) |path| status |= try chmodTree(sh, &o, mode_text.?, path);
    return status;
}

/// Changes one operand, and with `-R` each entry below it. Links inside are not followed.
fn chmodTree(sh: *Shell, o: *const ChmodOptions, mode: Bytes, root: Bytes) Error!u8 {
    assert(root.len <= max_len);
    assert(mode.len > 0);
    const a = sh.alloc();
    var pending: std.ArrayList(Bytes) = .empty;
    try pending.append(a, root);
    var status: u8 = 0;
    var steps: u32 = 0;
    while (pending.pop()) |path| : (steps += 1) {
        if (steps >= max_steps * 64) return error.Limit;
        const inner = !eql(path, root);
        if (inner) if (sh.lstat(a, path)) |l| if (isLink(l.meta.mode)) continue;
        const st = sh.stat(a, path) orelse {
            if (!o.quiet) _ = fail(
                sh,
                "chmod",
                1,
                "cannot access '{s}': No such file or directory",
                .{path},
            );
            status = 1;
            continue;
        };
        const old = st.meta.mode & 0o7777;
        const new = parseMode(mode, old, sh.env.umask, st.whole).?;
        _ = builtins.volumeOp(sh, .{ .op = .chmod, .path = path, .start = new }) catch |e| {
            if (!o.quiet) _ = fail(
                sh,
                "chmod",
                1,
                "changing permissions of '{s}': {s}",
                .{ path, reason(e) },
            );
            status = 1;
            continue;
        };
        try report(sh, o, path, old, new, st.meta.mode & files.mode_type);
        if (o.recursive and st.whole) {
            const names = try sh.listDir(a, path);
            var k = names.len;
            while (k > 0) {
                k -= 1;
                try pending.append(a, try a.print("{s}/{s}", .{ path, names[k] }));
            }
        }
    }
    return status;
}

fn report(
    sh: *Shell,
    o: *const ChmodOptions,
    path: Bytes,
    old: u32,
    new: u32,
    kind: u32,
) Error!void {
    assert(old <= 0o7777);
    assert(new <= 0o7777);
    if (!o.verbose and !o.changes) return;
    const ns = modeString(kind | new);
    if (old == new) {
        if (o.verbose) try sh.print(
            1,
            "mode of '{s}' retained as {o:0>4} ({s})\n",
            .{ path, new, ns[1..] },
        );
        return;
    }
    const os = modeString(kind | old);
    try sh.print(1, "mode of '{s}' changed from {o:0>4} ({s}) to {o:0>4} ({s})\n", .{
        path, old, os[1..], new, ns[1..],
    });
}

pub fn isLink(mode: u32) bool {
    assert(mode <= std.math.maxInt(u32));
    assert(files.mode_link != 0);
    return mode & files.mode_type == files.mode_link;
}

/// How much of a path must exist for `canonical`: GNU's `-e`, the default `-f`, and `-m`.
pub const Need = enum { all, parent, none };

/// A physical path, or the error that stopped its resolution.
pub const Resolved = union(enum) { path: Bytes, err: Error };

/// Resolves `path` against the working directory, following each symbolic link when
/// `follow` holds. `need` says how many components must exist.
pub fn canonical(sh: *Shell, path: Bytes, need: Need, follow: bool) Error!Resolved {
    assert(path.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    const full = if (path.len > 0 and path[0] == '/') path else try a.print(
        "{s}/{s}",
        .{ sh.env.phys orelse sh.env.cwd, path },
    );
    var rest: std.ArrayList(Bytes) = .empty;
    try pushParts(a, &rest, full);
    var cur: std.ArrayList(u8) = .empty;
    var hops: u32 = 0;
    var missing = false;
    var steps: u32 = 0;
    const slash = path.len > 1 and path[path.len - 1] == '/';
    while (rest.pop()) |part| : (steps += 1) {
        if (steps >= max_steps) return .{ .err = error.Loop };
        if (eql(part, ".")) continue;
        if (eql(part, "..")) {
            const cut = std.mem.findScalarLast(u8, cur.items, '/') orelse 0;
            cur.shrinkRetainingCapacity(cut);
            continue;
        }
        const last = rest.items.len == 0;
        const before = cur.items.len;
        try cur.print(a, "/{s}", .{part});
        if (missing) continue;
        const l = sh.lstat(a, cur.items) orelse {
            missing = true;
            if (need == .all or (need == .parent and !last)) return .{ .err = error.NotFound };
            continue;
        };
        if (follow and isLink(l.meta.mode)) {
            hops += 1;
            if (hops > max_hops) return .{ .err = error.Loop };
            const target = builtins.volumeOp(
                sh,
                .{ .op = .readlink, .path = cur.items },
            ) catch |e| return .{ .err = e };
            const owned = try a.dupe(u8, target.data);
            cur.shrinkRetainingCapacity(if (owned.len > 0 and owned[0] == '/') 0 else before);
            try pushParts(a, &rest, owned);
            continue;
        }
        const dir = l.whole;
        if (!dir and (!last or slash) and need != .none) return .{ .err = error.NotDirectory };
    }
    assert(hops <= max_hops);
    return .{ .path = if (cur.items.len == 0) "/" else cur.items };
}

/// Pushes a path's components so that `pop` returns them in order.
fn pushParts(a: Allocator, rest: *std.ArrayList(Bytes), path: Bytes) Error!void {
    assert(path.len <= max_len);
    var parts: std.ArrayList(Bytes) = .empty;
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |p| try parts.append(a, p);
    var k = parts.items.len;
    while (k > 0) {
        k -= 1;
        try rest.append(a, parts.items[k]);
    }
    assert(rest.items.len >= parts.items.len);
}

/// `readlink [-fem] [-nqsvz] FILE...`.
pub fn readlink(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var need: ?Need = null;
    var newline = true;
    var verbose = false;
    var nul = false;
    var names: std.ArrayList(Bytes) = .empty;
    for (argv[1..]) |arg| {
        if (arg.len < 2 or arg[0] != '-') {
            try names.append(a, arg);
            continue;
        }
        if (eql(arg, "--canonicalize")) need = .parent else if (eql(
            arg,
            "--canonicalize-existing",
        )) {
            need = .all;
        } else if (eql(
            arg,
            "--canonicalize-missing",
        )) need = .none else if (eql(arg, "--no-newline")) {
            newline = false;
        } else if (eql(arg, "--verbose")) verbose = true else for (arg[1..]) |c| switch (c) {
            'f' => need = .parent,
            'e' => need = .all,
            'm' => need = .none,
            'n' => newline = false,
            'v' => verbose = true,
            'q', 's' => verbose = false,
            'z' => nul = true,
            else => return usage(sh, "readlink", "invalid option -- '{c}'", .{c}),
        };
    }
    if (names.items.len == 0) return usage(sh, "readlink", "missing operand", .{});
    if (names.items.len > 1) newline = true;
    const end: Bytes = if (nul) "\x00" else if (newline) "\n" else "";
    var status: u8 = 0;
    for (names.items) |name| {
        const text: ?Bytes = if (need) |n| switch (try canonical(sh, name, n, true)) {
            .path => |p| p,
            .err => |e| blk: {
                if (verbose) _ = fail(sh, "readlink", 1, "{s}: {s}", .{ name, reason(e) });
                break :blk null;
            },
        } else blk: {
            const r = builtins.volumeOp(sh, .{ .op = .readlink, .path = name }) catch |e| {
                const why = if (e == error.NotFound) e else error.InvalidPath;
                if (verbose) _ = fail(sh, "readlink", 1, "{s}: {s}", .{ name, reason(why) });
                break :blk null;
            };
            break :blk try a.dupe(u8, r.data);
        };
        if (text) |t| try sh.print(1, "{s}{s}", .{ t, end }) else status = 1;
    }
    return status;
}

/// `realpath [-esmqz] [--relative-to=DIR] [--relative-base=DIR] [FILE...]`.
pub fn realpath(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var need: Need = .parent;
    var follow = true;
    var quiet = false;
    var nul = false;
    var to: ?Bytes = null;
    var base: ?Bytes = null;
    var names: std.ArrayList(Bytes) = .empty;
    for (argv[1..]) |arg| {
        if (arg.len < 2 or arg[0] != '-') {
            try names.append(a, arg);
        } else if (std.mem.startsWith(u8, arg, "--relative-to=")) {
            to = arg[14..];
        } else if (std.mem.startsWith(u8, arg, "--relative-base=")) {
            base = arg[16..];
        } else if (eql(arg, "--strip") or eql(arg, "--no-symlinks")) {
            follow = false;
        } else for (arg[1..]) |c| switch (c) {
            'e' => need = .all,
            'm' => need = .none,
            's' => follow = false,
            'q' => quiet = true,
            'z' => nul = true,
            'L', 'P' => {},
            else => return usage(sh, "realpath", "invalid option -- '{c}'", .{c}),
        };
    }
    if (names.items.len == 0) try names.append(a, ".");
    const to_abs = if (to) |t| try physical(sh, t, follow) else null;
    const base_abs = if (base) |b| try physical(sh, b, follow) else null;
    var status: u8 = 0;
    for (names.items) |name| {
        const r = try resolveFor(sh, name, need, follow);
        const p = switch (r) {
            .path => |p| p,
            .err => |e| {
                if (!quiet) _ = fail(sh, "realpath", 1, "{s}: {s}", .{ name, reason(e) });
                status = 1;
                continue;
            },
        };
        try sh.print(
            1,
            "{s}{c}",
            .{ try relative(a, p, to_abs, base_abs), @as(u8, if (nul) 0 else '\n') },
        );
    }
    return status;
}

/// A path made physical, or lexically absolute when `-s` keeps its links.
fn resolveFor(sh: *Shell, name: Bytes, need: Need, follow: bool) Error!Resolved {
    assert(name.len <= max_len);
    if (follow) return canonical(sh, name, need, true);
    const p = try sh.resolve(sh.alloc(), name);
    if (need == .all and !sh.exists(sh.alloc(), p)) return .{ .err = error.NotFound };
    assert(p.len > 0);
    return .{ .path = p };
}

fn physical(sh: *Shell, path: Bytes, follow: bool) Error!Bytes {
    assert(path.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    return switch (try resolveFor(sh, path, .none, follow)) {
        .path => |p| p,
        .err => try sh.resolve(sh.alloc(), path),
    };
}

/// `p` relative to `to`, as `realpath --relative-to` prints it. `base` limits which paths
/// become relative: a path outside it stays absolute.
fn relative(a: Allocator, p: Bytes, to: ?Bytes, base: ?Bytes) Error!Bytes {
    assert(p.len > 0);
    assert(p[0] == '/');
    const t = to orelse base orelse return p;
    if (base) |b| {
        if (!within(p, b)) return p;
        if (!within(t, b)) return p;
    }
    var common: u32 = 0;
    var k: u32 = 0;
    while (k <= p.len and k <= t.len) : (k += 1) {
        const pe = k == p.len or p[k] == '/';
        const te = k == t.len or t[k] == '/';
        if (pe and te) common = k;
        if (k == p.len or k == t.len or p[k] != t[k]) break;
    }
    var out: std.ArrayList(u8) = .empty;
    var up = std.mem.tokenizeScalar(u8, t[common..], '/');
    while (up.next()) |_| try out.appendSlice(a, if (out.items.len == 0) ".." else "/..");
    const down = std.mem.trimStart(u8, p[common..], "/");
    if (down.len > 0) {
        if (out.items.len > 0) try out.append(a, '/');
        try out.appendSlice(a, down);
    }
    return if (out.items.len == 0) "." else out.items;
}

fn within(p: Bytes, dir: Bytes) bool {
    assert(p.len > 0);
    assert(dir.len > 0);
    if (eql(dir, "/")) return true;
    return std.mem.startsWith(u8, p, dir) and (p.len == dir.len or p[dir.len] == '/');
}

/// The clock's current time in nanoseconds, without advancing it.
fn now(sh: *Shell) i64 {
    assert(sh.frames.items.len <= interp.max_frames);
    const t = if (sh.tree) |tree| @max(sh.now, tree.currentTime()) else sh.now;
    assert(t >= sh.now);
    return t;
}

/// `touch -t [[CC]YY]MMDDhhmm[.ss]` in seconds since the epoch, UTC.
fn stampTime(text: Bytes) ?i64 {
    assert(text.len <= max_len);
    const dot = std.mem.findScalar(u8, text, '.');
    const main = if (dot) |d| text[0..d] else text;
    const secs: i64 = if (dot) |d| std.fmt.parseInt(
        u8,
        text[d + 1 ..],
        10,
    ) catch return null else 0;
    if (dot != null and text.len - dot.? != 3) return null;
    for (main) |c| if (!std.ascii.isDigit(c)) return null;
    const year: i64, const rest: Bytes = switch (main.len) {
        8 => .{ 1970, main },
        10 => blk: {
            const yy = std.fmt.parseInt(i64, main[0..2], 10) catch return null;
            break :blk .{ if (yy >= 69) 1900 + yy else 2000 + yy, main[2..] };
        },
        12 => .{ std.fmt.parseInt(i64, main[0..4], 10) catch return null, main[4..] },
        else => return null,
    };
    assert(rest.len == 8);
    const f = [4]u8{
        std.fmt.parseInt(u8, rest[0..2], 10) catch return null,
        std.fmt.parseInt(u8, rest[2..4], 10) catch return null,
        std.fmt.parseInt(u8, rest[4..6], 10) catch return null,
        std.fmt.parseInt(u8, rest[6..8], 10) catch return null,
    };
    if (f[0] < 1 or f[0] > 12 or f[1] < 1 or f[1] > 31 or f[2] > 23 or f[3] > 59 or secs > 60)
        return null;
    return epochOf(year, f[0], f[1]) + @as(i64, f[2]) * 3600 + @as(i64, f[3]) * 60 + secs;
}

/// Seconds from the epoch to a civil date at midnight UTC (Hinnant's `days_from_civil`).
pub fn epochOf(year: i64, month: u8, day: u8) i64 {
    assert(month >= 1);
    assert(month <= 12);
    const y = if (month <= 2) year - 1 else year;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const m: i64 = month;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return (era * 146097 + doe - 719468) * 86400;
}

/// The dates `touch -d` and `date -d` read: `@SECONDS`, ISO dates with an optional time,
/// and relative forms such as `2 days ago` and `yesterday`. Nanoseconds since the epoch.
pub fn parseDate(text: Bytes, current: i64) ?i64 {
    assert(text.len <= max_len);
    assert(current <= std.math.maxInt(i64));
    const t = std.mem.trim(u8, text, " ");
    if (t.len == 0) return @divFloor(current, ns_per_s) * ns_per_s;
    if (t[0] == '@') {
        const secs = std.fmt.parseInt(i64, t[1..], 10) catch return null;
        return nanoseconds(secs, 0);
    }
    if (eql(t, "now") or eql(t, "today")) return current;
    if (eql(t, "yesterday")) return current - 86400 * ns_per_s;
    if (eql(t, "tomorrow")) return current + 86400 * ns_per_s;
    if (relativeDate(t, current)) |v| return v;
    return isoDate(t);
}

fn relativeDate(t: Bytes, current: i64) ?i64 {
    assert(t.len > 0);
    var words = std.mem.tokenizeScalar(u8, t, ' ');
    const n = std.fmt.parseInt(i64, words.next() orelse return null, 10) catch return null;
    const unit = words.next() orelse return null;
    assert(unit.len > 0);
    const ago = if (words.next()) |w| eql(w, "ago") else false;
    const units = [_]struct { name: Bytes, secs: i64 }{
        .{ .name = "second", .secs = 1 },    .{ .name = "minute", .secs = 60 },
        .{ .name = "hour", .secs = 3600 },   .{ .name = "day", .secs = 86400 },
        .{ .name = "week", .secs = 604800 },
    };
    for (units) |u| if (std.mem.startsWith(u8, unit, u.name)) {
        const secs = std.math.mul(i64, n, u.secs) catch return null;
        const delta = nanoseconds(secs, 0) orelse return null;
        const at = if (ago) std.math.sub(i64, current, delta) else std.math.add(i64, current, delta);
        return at catch null;
    };
    return null;
}

fn isoDate(t: Bytes) ?i64 {
    assert(t.len > 0);
    assert(t.len <= max_len);
    if (t.len < 10 or t[4] != '-' or t[7] != '-') return null;
    const year = std.fmt.parseInt(i64, t[0..4], 10) catch return null;
    const month = std.fmt.parseInt(u8, t[5..7], 10) catch return null;
    const day = std.fmt.parseInt(u8, t[8..10], 10) catch return null;
    if (month < 1 or month > 12 or day < 1 or day > 31) return null;
    var secs = epochOf(year, month, day);
    var frac: i64 = 0;
    if (t.len > 10) {
        if (t[10] != ' ' and t[10] != 'T') return null;
        const clock = std.mem.trimEnd(u8, t[11..], "Z");
        if (clock.len < 5 or clock[2] != ':') return null;
        const h = std.fmt.parseInt(i64, clock[0..2], 10) catch return null;
        const m = std.fmt.parseInt(i64, clock[3..5], 10) catch return null;
        var s: i64 = 0;
        if (clock.len >= 8 and clock[5] == ':') {
            s = std.fmt.parseInt(i64, clock[6..8], 10) catch return null;
            if (clock.len > 9 and clock[8] == '.') {
                const digits = clock[9..@min(clock.len, 18)];
                frac = std.fmt.parseInt(i64, digits, 10) catch return null;
                for (digits.len..9) |_| frac *= 10;
            }
        } else if (clock.len != 5) return null;
        secs += h * 3600 + m * 60 + s;
    }
    return nanoseconds(secs, frac);
}

/// The time `frac` nanoseconds after `secs` seconds, or null outside the years 1677 to 2262, which
/// the volume's 64-bit times hold.
fn nanoseconds(secs: i64, frac: i64) ?i64 {
    assert(frac >= 0);
    assert(frac < ns_per_s);
    const whole = std.math.mul(i64, secs, ns_per_s) catch return null;
    return std.math.add(i64, whole, frac) catch null;
}

const TouchOptions = struct {
    create: bool = true,
    access: bool = true,
    modify: bool = true,
    /// `-h` sets the times of a symbolic link itself, and creates no file.
    no_deref: bool = false,
    time: ?i64 = null,
};

/// `touch [-acm] [-t STAMP | -d DATE | -r FILE] FILE...`.
pub fn touch(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var o: TouchOptions = .{};
    var names: std.ArrayList(Bytes) = .empty;
    var only_a = false;
    var only_m = false;
    var operands = false;
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (operands or arg.len < 2 or arg[0] != '-') {
            try names.append(a, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            operands = true;
            continue;
        }
        var k: u32 = 1;
        while (k < arg.len) : (k += 1) switch (arg[k]) {
            'c' => o.create = false,
            'a' => only_a = true,
            'm' => only_m = true,
            'f' => {},
            'h' => o.no_deref = true,
            't', 'd', 'r' => {
                const value = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
                    i += 1;
                    if (i >= argv.len) return usage(
                        sh,
                        "touch",
                        "option requires an argument -- '{c}'",
                        .{arg[k]},
                    );
                    break :blk argv[i];
                };
                o.time = (try touchTime(sh, arg[k], value)) orelse return 1;
                break;
            },
            else => return usage(sh, "touch", "invalid option -- '{c}'", .{arg[k]}),
        };
    }
    if (only_a and !only_m) o.modify = false;
    if (only_m and !only_a) o.access = false;
    if (names.items.len == 0) return usage(sh, "touch", "missing file operand", .{});
    var status: u8 = 0;
    for (names.items) |name| status |= try touchOne(sh, &o, name);
    return status;
}

/// The time a `-t`, `-d` or `-r` option names, or null after reporting a bad one.
fn touchTime(sh: *Shell, letter: u8, value: Bytes) Error!?i64 {
    assert(value.len <= max_len);
    assert(letter != 0);
    switch (letter) {
        't' => if (stampTime(value)) |s| if (nanoseconds(s, 0)) |t| return t,
        'd' => {
            if (parseDate(value, now(sh))) |t| return t;
            if (try dates.instantOf(sh, value, now(sh))) |t| return t;
        },
        else => {
            const st = sh.stat(sh.alloc(), value) orelse {
                _ = fail(
                    sh,
                    "touch",
                    1,
                    "failed to get attributes of '{s}': No such file or directory",
                    .{value},
                );
                return null;
            };
            return st.meta.mtime;
        },
    }
    _ = fail(sh, "touch", 1, "invalid date format \u{2018}{s}\u{2019}", .{value});
    return null;
}

fn touchOne(sh: *Shell, o: *const TouchOptions, name: Bytes) Error!u8 {
    assert(name.len <= max_len);
    const a = sh.alloc();
    // An empty name is no file, though the volume resolves it to the working directory.
    if (name.len == 0) {
        if (!o.create) return 0;
        return fail(sh, "touch", 1, "cannot touch '': No such file or directory", .{});
    }
    const old = if (o.no_deref) sh.lstat(a, name) else sh.stat(a, name);
    if (old == null) {
        if (!o.create) return 0;
        // GNU touch creates no file through `-h`, and reports the missing one.
        if (o.no_deref) {
            const text = "setting times of '{s}': No such file or directory";
            return fail(sh, "touch", 1, text, .{name});
        }
        _ = sh.fileOp(.append, name, "") catch |e| {
            return fail(sh, "touch", 1, "cannot touch '{s}': {s}", .{ name, reason(e) });
        };
        if (sh.env.umask != 0o022) {
            const mode = 0o666 & ~sh.env.umask;
            _ = try builtins.volumeOp(sh, .{ .op = .chmod, .path = name, .start = mode });
        }
        if (o.time == null) return 0;
    }
    const t = o.time orelse sh.tick();
    const found = if (o.no_deref) sh.lstat(a, name) else sh.stat(a, name);
    const meta = (found orelse return 1).meta;
    assert(meta.mode != 0);
    _ = builtins.volumeOp(sh, .{
        .op = .utimes,
        .path = name,
        .whole = o.no_deref,
        .atime = if (o.access) t else meta.atime,
        .mtime = if (o.modify) t else meta.mtime,
    }) catch |e| return fail(sh, "touch", 1, "setting times of '{s}': {s}", .{ name, reason(e) });
    return 0;
}

const LnOptions = struct {
    symbolic: bool = false,
    force: bool = false,
    no_deref: bool = false,
    verbose: bool = false,
    relative: bool = false,
    no_dir: bool = false,
    dir: ?Bytes = null,
};

/// `ln [-sfnvrT] [-t DIR] TARGET... [LINK]`.
pub fn ln(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var o: LnOptions = .{};
    var words: std.ArrayList(Bytes) = .empty;
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (arg.len < 2 or arg[0] != '-') {
            try words.append(a, arg);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--target-directory=")) {
            o.dir = arg[19..];
            continue;
        }
        if (eql(arg, "--symbolic")) o.symbolic = true else if (eql(arg, "--force")) {
            o.force = true;
        } else for (arg[1..], 1..) |c, k| switch (c) {
            's' => o.symbolic = true,
            'f' => o.force = true,
            'n', 'h' => o.no_deref = true,
            'v' => o.verbose = true,
            'r' => o.relative = true,
            'T' => o.no_dir = true,
            'L', 'P', 'i', 'b' => {},
            't' => {
                if (k + 1 < arg.len) {
                    o.dir = arg[k + 1 ..];
                } else {
                    i += 1;
                    if (i >= argv.len) return usage(
                        sh,
                        "ln",
                        "option requires an argument -- 't'",
                        .{},
                    );
                    o.dir = argv[i];
                }
                break;
            },
            else => return usage(sh, "ln", "invalid option -- '{c}'", .{c}),
        };
    }
    return lnRun(sh, &o, words.items);
}

fn lnRun(sh: *Shell, o: *const LnOptions, w: []const Bytes) Error!u8 {
    assert(w.len <= max_len);
    assert(w.len < max_len);
    const a = sh.alloc();
    if (w.len == 0) return usage(sh, "ln", "missing file operand", .{});
    if (o.dir) |d| {
        var status: u8 = 0;
        for (w) |t| status |= try lnOne(
            sh,
            o,
            t,
            try a.print("{s}/{s}", .{ d, std.fs.path.basename(t) }),
        );
        return status;
    }
    if (w.len == 1) return lnOne(sh, o, w[0], std.fs.path.basename(w[0]));
    const last = w[w.len - 1];
    const into = !o.no_dir and isDirTarget(sh, o, last);
    if (w.len > 2 and !into) return fail(sh, "ln", 1, "target '{s}' is not a directory", .{last});
    if (!into) return lnOne(sh, o, w[0], last);
    var status: u8 = 0;
    for (w[0 .. w.len - 1]) |t| {
        const name = try a.print(
            "{s}/{s}",
            .{ std.mem.trimEnd(u8, last, "/"), std.fs.path.basename(t) },
        );
        status |= try lnOne(sh, o, t, name);
    }
    return status;
}

/// Whether the last operand is a directory to link into. `-n` treats a link to a
/// directory as a file.
fn isDirTarget(sh: *Shell, o: *const LnOptions, path: Bytes) bool {
    assert(path.len <= max_len);
    const a = sh.alloc();
    if (o.no_deref) if (sh.lstat(a, path)) |l| if (isLink(l.meta.mode)) return false;
    assert(sh.frames.items.len <= interp.max_frames);
    return sh.isDir(a, path);
}

fn lnOne(sh: *Shell, o: *const LnOptions, target: Bytes, name: Bytes) Error!u8 {
    assert(target.len <= max_len);
    assert(name.len <= max_len);
    const a = sh.alloc();
    const kind = if (o.symbolic) "symbolic link" else "hard link";
    if (!o.symbolic) {
        const st = sh.stat(a, target) orelse
            return fail(
                sh,
                "ln",
                1,
                "failed to access '{s}': No such file or directory",
                .{target},
            );
        if (st.whole) return fail(
            sh,
            "ln",
            1,
            "{s}: hard link not allowed for directory",
            .{target},
        );
    }
    // GNU ln refuses to replace a file with a hard link to itself.
    if (!o.symbolic) if (sh.stat(a, name)) |d| if (sameEntry(sh, target, d.path)) {
        return fail(sh, "ln", 1, "'{s}' and '{s}' are the same file", .{ target, name });
    };
    if (sh.lstat(a, name)) |l| {
        if (!o.force) return fail(
            sh,
            "ln",
            1,
            "failed to create {s} '{s}': File exists",
            .{ kind, name },
        );
        if (l.whole) return fail(sh, "ln", 1, "cannot overwrite directory '{s}'", .{name});
        _ = builtins.volumeOp(sh, .{ .op = .remove, .path = name }) catch |e|
            return fail(sh, "ln", 1, "cannot remove '{s}': {s}", .{ name, reason(e) });
    }
    const stored = if (o.relative and o.symbolic) try relativeTarget(sh, target, name) else target;
    const r: files.Request = if (o.symbolic)
        .{ .op = .symlink, .path = name, .a = stored }
    else
        .{ .op = .link, .path = try sh.resolve(a, target), .a = try sh.resolve(a, name) };
    _ = builtins.volumeOp(sh, r) catch |e|
        return fail(sh, "ln", 1, "failed to create {s} '{s}': {s}", .{ kind, name, reason(e) });
    if (o.verbose) try sh.print(
        1,
        "'{s}' {s} '{s}'\n",
        .{ name, if (o.symbolic) "->" else "=>", stored },
    );
    return 0;
}

/// Whether `path`, followed through links, is the file at `resolved`.
fn sameEntry(sh: *Shell, path: Bytes, resolved: Bytes) bool {
    assert(path.len <= max_len);
    assert(resolved.len <= max_len);
    const st = sh.stat(sh.alloc(), path) orelse return false;
    return eql(st.path, resolved);
}

/// `ln -r`: the target as a path from the link's directory.
fn relativeTarget(sh: *Shell, target: Bytes, name: Bytes) Error!Bytes {
    assert(target.len <= max_len);
    const a = sh.alloc();
    const t = switch (try canonical(sh, target, .none, true)) {
        .path => |p| p,
        .err => try sh.resolve(a, target),
    };
    const full = try sh.resolve(a, name);
    const dir_name = std.fs.path.dirname(full) orelse "/";
    const dir = switch (try canonical(sh, dir_name, .none, true)) {
        .path => |p| p,
        .err => dir_name,
    };
    assert(dir.len > 0);
    return relative(a, t, dir, null);
}

/// One entry `stat` describes: its name as given, the reply, and the link target.
const Entry = struct { name: Bytes, st: files.Reply, target: ?Bytes, dev_null: bool };

/// GNU's file type words for `%F`.
fn typeName(e: Entry) Bytes {
    assert(e.name.len <= max_len);
    assert(e.st.meta.mode != 0);
    if (e.dev_null) return "character special file";
    return switch (e.st.meta.mode & files.mode_type) {
        files.mode_directory => "directory",
        files.mode_link => "symbolic link",
        else => if (e.st.count == 0) "regular empty file" else "regular file",
    };
}

/// `2024-01-02 03:04:05.000000000 +0000`, as `%y` and `ls --full-time` print a time.
pub fn fullTime(a: Allocator, ns: i64) Error!Bytes {
    assert(ns <= std.math.maxInt(i64));
    const secs = @divFloor(ns, ns_per_s);
    const frac: u64 = @intCast(@mod(ns, ns_per_s));
    var out: std.ArrayList(u8) = .empty;
    try @import("clock.zig").strftime(a, &out, "%Y-%m-%d %H:%M:%S", secs);
    try out.print(a, ".{d:0>9} +0000", .{frac});
    assert(out.items.len >= 19);
    return out.items;
}

/// Blocks of 512 bytes a file of `size` bytes holds on a file system of 4 KiB blocks.
pub fn blocks(size: u64) u64 {
    assert(size <= std.math.maxInt(u64) / 2);
    assert(4096 % 512 == 0);
    return (size + 4095) / 4096 * 8;
}

/// Expands one `%` directive of `stat -c`. Returns the bytes `spec` used after the `%`.
fn directive(sh: *Shell, out: *std.ArrayList(u8), e: Entry, spec: Bytes) Error!u32 {
    assert(spec.len > 0);
    assert(spec.len <= max_len);
    const a = sh.alloc();
    var k: u32 = 0;
    while (k < spec.len and std.mem.findScalar(u8, "-+ #0123456789.", spec[k]) != null) k += 1;
    if (k >= spec.len) {
        try out.append(a, '%');
        try out.appendSlice(a, spec);
        return @intCast(spec.len);
    }
    const flags_text = spec[0..k];
    const m = e.st.meta;
    const c = spec[k];
    var precision: ?u32 = null;
    var width_text = flags_text;
    if (std.mem.findScalar(u8, flags_text, '.')) |dot| {
        precision = std.fmt.parseInt(u32, flags_text[dot + 1 ..], 10) catch 9;
        width_text = flags_text[0..dot];
    }
    const value: Bytes = switch (c) {
        'a' => try a.print("{o}", .{m.mode & 0o7777}),
        'A' => try a.dupe(u8, &modeString(if (e.dev_null) 0o020666 else m.mode)),
        'b' => try a.print("{d}", .{blocks(e.st.count)}),
        'B' => "512",
        'f' => try a.print("{x}", .{m.mode}),
        'F' => typeName(e),
        'g', 'u' => try a.print("{d}", .{if (c == 'g') m.gid else m.uid}),
        'G', 'U' => "root",
        'h' => try a.print("{d}", .{m.nlink}),
        'i' => try a.print("{d}", .{inode(e)}),
        'n' => e.name,
        'N' => if (e.target) |t| try a.print(
            "'{s}' -> '{s}'",
            .{ e.name, t },
        ) else try a.print("'{s}'", .{e.name}),
        'o' => "4096",
        's' => try a.print("{d}", .{e.st.count}),
        'd', 'D', 't', 'T' => "0",
        'x', 'y', 'z', 'w' => try fullTime(a, timeOf(m, c)),
        'X', 'Y', 'Z', 'W' => try epochText(a, timeOf(m, std.ascii.toLower(c)), precision),
        '%' => "%",
        else => "?",
    };
    try pad(a, out, value, width_text, c);
    return k + 1;
}

fn timeOf(m: files.Meta, c: u8) i64 {
    assert(c != 0);
    assert(m.mode != 0);
    return switch (c) {
        'x' => m.atime,
        'y' => m.mtime,
        'z' => m.ctime,
        else => m.birthtime,
    };
}

fn epochText(a: Allocator, ns: i64, precision: ?u32) Error!Bytes {
    assert(ns <= std.math.maxInt(i64));
    const secs = @divFloor(ns, ns_per_s);
    const digits = precision orelse return a.print("{d}", .{secs});
    if (digits == 0) return a.print("{d}", .{secs});
    const frac: u64 = @intCast(@mod(ns, ns_per_s));
    const text = try a.print("{d:0>9}", .{frac});
    assert(text.len == 9);
    return a.print("{d}.{s}", .{ secs, text[0..@min(digits, 9)] });
}

/// A stable number for an entry, the same for two names of one hard-linked file.
fn inode(e: Entry) u64 {
    assert(e.name.len <= max_len);
    const m = e.st.meta;
    const h = std.hash.Wyhash.hash(0, std.mem.asBytes(&m));
    assert(m.mode != 0);
    return h % 10_000_000 + 2;
}

/// Pads a value to `%10s` or `%-4n` widths. A zero flag pads numbers with zeros.
fn pad(a: Allocator, out: *std.ArrayList(u8), value: Bytes, spec: Bytes, c: u8) Error!void {
    assert(value.len <= max_len);
    const left = std.mem.findScalar(u8, spec, '-') != null;
    const zero = !left and std.mem.findScalar(u8, "asbfghiuoXYZW", c) != null and
        std.mem.trimStart(
            u8,
            spec,
            "-+ #",
        ).len > 0 and std.mem.trimStart(u8, spec, "-+ #")[0] == '0';
    const digits = std.mem.trimStart(u8, spec, "-+ #0");
    const width = std.fmt.parseInt(u32, digits, 10) catch 0;
    const fill = if (width > value.len) width - value.len else 0;
    if (!left) try out.appendNTimes(a, if (zero) '0' else ' ', fill);
    try out.appendSlice(a, value);
    if (left) try out.appendNTimes(a, ' ', fill);
    assert(out.items.len >= value.len);
}

/// Expands a `stat` format: `%` directives, and with `--printf` backslash escapes.
fn format(sh: *Shell, e: Entry, fmt: Bytes, escapes: bool) Error!Bytes {
    assert(fmt.len <= max_len);
    const a = sh.alloc();
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < fmt.len) : (i += 1) {
        const ch = fmt[i];
        if (ch == '%' and i + 1 < fmt.len) {
            i += try directive(sh, &out, e, fmt[i + 1 ..]);
        } else if (ch == '\\' and escapes and i + 1 < fmt.len) {
            i += 1;
            try out.append(a, switch (fmt[i]) {
                'n' => '\n',
                't' => '\t',
                '\\' => '\\',
                'a' => 7,
                'r' => '\r',
                '0' => 0,
                else => fmt[i],
            });
        } else try out.append(a, ch);
    }
    assert(i >= fmt.len);
    return out.items;
}

const StatOptions = struct {
    format: ?Bytes = null,
    printf: bool = false,
    follow: bool = false,
    terse: bool = false,
};

/// `stat [-L] [-t] [-c FORMAT | --printf FORMAT] FILE...`.
pub fn stat(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var o: StatOptions = .{};
    var names: std.ArrayList(Bytes) = .empty;
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.startsWith(u8, arg, "--format=") or std.mem.startsWith(u8, arg, "--printf=")) {
            o.format = arg[9..];
            o.printf = arg[2] == 'p';
        } else if (eql(arg, "-c") or eql(arg, "--format") or eql(arg, "--printf")) {
            i += 1;
            if (i >= argv.len) return usage(sh, "stat", "option requires an argument -- 'c'", .{});
            o.format = argv[i];
            o.printf = eql(arg, "--printf");
        } else if (eql(arg, "-L") or eql(arg, "--dereference")) {
            o.follow = true;
        } else if (eql(arg, "-t") or eql(arg, "--terse")) {
            o.terse = true;
        } else if (eql(arg, "-f")) {
            o.format = "%n";
        } else try names.append(a, arg);
    }
    if (names.items.len == 0) return usage(sh, "stat", "missing operand", .{});
    var status: u8 = 0;
    for (names.items) |name| {
        const e = entry(sh, name, o.follow) orelse {
            status = fail(sh, "stat", 1, "cannot statx '{s}': No such file or directory", .{name});
            continue;
        };
        const fmt = o.format orelse if (o.terse) terse_format else null;
        if (fmt) |f| {
            const text = try format(sh, e, f, o.printf);
            try sh.print(1, "{s}{s}", .{ text, if (o.printf) "" else "\n" });
        } else {
            const arrow = if (e.target) |t| try a.print(" -> {s}", .{t}) else "";
            try sh.print(1, "  File: {s}{s}", .{ name, arrow });
            try sh.write(1, try format(sh, e, default_format, true));
        }
    }
    return status;
}

const terse_format: Bytes = "%n %s %b %f %u %g %d %i %h %t %T %X %Y %Z %W %o";
const default_format = "\\n  Size: %-10s\\tBlocks: %-10b IO Block: %-6o %F\\n" ++
    "Device: %Dh/%dd\\tInode: %-11i Links: %h\\n" ++
    "Access: (%04a/%A)  Uid: (%5u/%8U)   Gid: (%5g/%8G)\\n" ++
    "Access: %x\\nModify: %y\\nChange: %z\\n Birth: %w\\n";

fn entry(sh: *Shell, name: Bytes, follow: bool) ?Entry {
    assert(name.len <= max_len);
    const a = sh.alloc();
    const full = sh.resolve(a, name) catch return null;
    const dev_null = eql(full, "/dev/null");
    const st = (if (follow) sh.stat(a, name) else sh.lstat(a, name)) orelse return null;
    var target: ?Bytes = null;
    if (!follow and isLink(st.meta.mode)) {
        const r = builtins.volumeOp(sh, .{ .op = .readlink, .path = name }) catch return null;
        target = a.dupe(u8, r.data) catch return null;
    }
    assert(full.len > 0);
    return .{ .name = name, .st = st, .target = target, .dev_null = dev_null };
}

/// `mkdir [-pv] [-m MODE] DIR...`. `-m` modes start from `a=rwx` and ignore the umask.
pub fn mkdir(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var parents = false;
    var verbose = false;
    var mode_text: ?Bytes = null;
    var names: std.ArrayList(Bytes) = .empty;
    var operands = false;
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (operands or arg.len < 2 or arg[0] != '-') {
            try names.append(a, arg);
        } else if (eql(arg, "--")) operands = true else if (eql(arg, "--parents")) {
            parents = true;
        } else if (eql(arg, "--verbose")) {
            verbose = true;
        } else if (std.mem.startsWith(
            u8,
            arg,
            "--mode=",
        )) mode_text = arg[7..] else for (arg[1..], 1..) |c, k| switch (c) {
            'p' => parents = true,
            'v' => verbose = true,
            'm' => {
                if (k + 1 < arg.len) mode_text = arg[k + 1 ..] else {
                    i += 1;
                    if (i >= argv.len) return usage(
                        sh,
                        "mkdir",
                        "option requires an argument -- 'm'",
                        .{},
                    );
                    mode_text = argv[i];
                }
                break;
            },
            else => return usage(sh, "mkdir", "invalid option -- '{c}'", .{c}),
        };
    }
    const mode: ?u32 = if (mode_text) |t| parseMode(t, 0o777, 0, true) orelse
        return fail(sh, "mkdir", 1, "invalid mode \u{2018}{s}\u{2019}", .{t}) else null;
    if (names.items.len == 0) return usage(sh, "mkdir", "missing operand", .{});
    var status: u8 = 0;
    for (names.items) |name| {
        // An empty name is no directory, though the volume resolves it to the working one.
        if (name.len == 0) {
            const text = "cannot create directory \u{2018}\u{2019}: No such file or directory";
            status |= fail(sh, "mkdir", 1, text, .{});
            continue;
        }
        status |= if (parents) try makeParents(
            sh,
            name,
            mode,
            verbose,
        ) else try makeOne(sh, name, mode, verbose);
    }
    return status;
}

fn makeOne(sh: *Shell, name: Bytes, mode: ?u32, verbose: bool) Error!u8 {
    assert(name.len <= max_len);
    _ = builtins.volumeOp(sh, .{ .op = .mkdir, .path = name }) catch |e|
        return fail(
            sh,
            "mkdir",
            1,
            "cannot create directory \u{2018}{s}\u{2019}: {s}",
            .{ name, reason(e) },
        );
    const umasked = 0o777 & ~sh.env.umask;
    const want = mode orelse umasked;
    if (want != 0o755) _ = try builtins.volumeOp(
        sh,
        .{ .op = .chmod, .path = name, .start = want },
    );
    if (verbose) try sh.print(1, "mkdir: created directory '{s}'\n", .{name});
    assert(want <= 0o7777);
    return 0;
}

/// `mkdir -p`: each component in turn, as typed, so `d/e/../f` makes `d/e` and `d/f`.
fn makeParents(sh: *Shell, name: Bytes, mode: ?u32, verbose: bool) Error!u8 {
    assert(name.len <= max_len);
    const a = sh.alloc();
    var end: u32 = 0;
    var steps: u32 = 0;
    while (end < name.len) : (steps += 1) {
        if (steps >= max_steps) return error.Limit;
        while (end < name.len and name[end] == '/') end += 1;
        while (end < name.len and name[end] != '/') end += 1;
        const prefix = std.mem.trimEnd(u8, name[0..end], "/");
        if (prefix.len == 0) continue;
        const last = std.mem.trimStart(u8, name[end..], "/").len == 0;
        if (sh.stat(a, prefix)) |st| {
            if (st.whole) continue;
            const why: Error = if (last) error.Exists else error.NotDirectory;
            return fail(
                sh,
                "mkdir",
                1,
                "cannot create directory \u{2018}{s}\u{2019}: {s}",
                .{ prefix, reason(why) },
            );
        }
        const parent_mode = (0o777 & ~sh.env.umask) | 0o300;
        const status = try makeOne(sh, prefix, if (last) mode else parent_mode, verbose);
        if (status != 0) return status;
    }
    assert(end <= name.len);
    return 0;
}

const MktempOptions = struct {
    dir: bool = false,
    dry: bool = false,
    quiet: bool = false,
    prefix: ?Bytes = null,
    tmpdir: ?Bytes = null,
    suffix: Bytes = "",
};

/// `mktemp [-dqu] [-p DIR] [-t PREFIX] [--suffix=S] [TEMPLATE...]`. A `-t` argument without
/// X's is BSD's prefix, and several templates make one name each, as BSD does (D016).
pub fn mktemp(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var o: MktempOptions = .{};
    var templates: std.ArrayList(Bytes) = .empty;
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.startsWith(u8, arg, "--suffix=")) {
            o.suffix = arg[9..];
        } else if (std.mem.startsWith(u8, arg, "--tmpdir=")) {
            o.tmpdir = arg[9..];
        } else if (eql(arg, "--tmpdir")) {
            o.tmpdir = "";
        } else if (arg.len >= 2 and arg[0] == '-') {
            for (arg[1..], 1..) |c, k| switch (c) {
                'd' => o.dir = true,
                'u' => o.dry = true,
                'q' => o.quiet = true,
                'p', 't' => {
                    const v = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
                        i += 1;
                        if (i >= argv.len) return usage(
                            sh,
                            "mktemp",
                            "option requires an argument -- '{c}'",
                            .{c},
                        );
                        break :blk argv[i];
                    };
                    if (c == 'p') o.tmpdir = v else o.prefix = v;
                    break;
                },
                else => return usage(sh, "mktemp", "invalid option -- '{c}'", .{c}),
            };
        } else try templates.append(a, arg);
    }
    if (o.prefix) |p| try templates.append(a, p);
    if (templates.items.len == 0) try templates.append(a, "tmp.XXXXXXXXXX");
    var status: u8 = 0;
    for (templates.items) |t| status |= try makeTemp(sh, &o, t);
    return status;
}

/// `/tmp`, or the first root the shell may write when its grants leave `/tmp` out.
fn defaultTmp(sh: *Shell) Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    var roots = std.mem.splitScalar(u8, sh.access.write, 0);
    const first = roots.first();
    var it = std.mem.splitScalar(u8, sh.access.write, 0);
    while (it.next()) |r| if (eql(r, "/tmp") or eql(r, "/")) return "/tmp";
    assert(first.len <= max_len);
    return if (first.len > 0) first else "/tmp";
}

/// The directory a name goes in: `-p`, or TMPDIR for `-t` and the default template, else
/// the working directory (null).
fn tempDir(sh: *Shell, o: *const MktempOptions, template: Bytes) ?Bytes {
    assert(template.len <= max_len);
    const v = sh.env.vars.get("TMPDIR");
    const set = v != null and v.?.value == .scalar and v.?.value.scalar.len > 0;
    const env_tmp: Bytes = if (set) v.?.value.scalar else defaultTmp(sh);
    if (o.tmpdir) |d| return if (d.len == 0) env_tmp else d;
    const in_tmp = o.prefix != null or eql(template, "tmp.XXXXXXXXXX");
    assert(env_tmp.len > 0);
    return if (in_tmp) env_tmp else null;
}

fn makeTemp(sh: *Shell, o: *const MktempOptions, template: Bytes) Error!u8 {
    assert(template.len <= max_len);
    assert(o.suffix.len <= max_len);
    const a = sh.alloc();
    const bsd_prefix = o.prefix != null and eql(template, o.prefix.?) and
        std.mem.find(u8, template, "XXX") == null;
    const pattern = if (bsd_prefix) try a.print("{s}.XXXXXXXXXX", .{template}) else template;
    var xs: u32 = 0;
    while (xs < pattern.len and pattern[pattern.len - 1 - xs] == 'X') xs += 1;
    if (xs < 3) return fail(
        sh,
        "mktemp",
        1,
        "too few X's in template \u{2018}{s}\u{2019}",
        .{template},
    );
    const dir = tempDir(sh, o, template);
    for (0..100) |_| {
        const name = try a.dupe(u8, pattern);
        for (name[name.len - xs ..]) |*c| {
            sh.random = sh.random *% 1103515245 +% 12345;
            const chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
            c.* = chars[(sh.random >> 16) % chars.len];
        }
        const path = if (dir) |d| try a.print(
            "{s}/{s}{s}",
            .{ std.mem.trimEnd(u8, d, "/"), name, o.suffix },
        ) else try a.print("{s}{s}", .{ name, o.suffix });
        if (sh.lstat(a, path) != null) continue;
        if (!o.dry) {
            const r: files.Request = if (o.dir) .{ .op = .mkdir, .path = path } else .{
                .op = .create,
                .path = path,
            };
            _ = builtins.volumeOp(sh, r) catch |e| {
                if (o.quiet) return 1;
                const kind = if (o.dir) "directory" else "file";
                return fail(
                    sh,
                    "mktemp",
                    1,
                    "failed to create {s} via template \u{2018}{s}\u{2019}: {s}",
                    .{ kind, template, reason(e) },
                );
            };
            const mode: u32 = if (o.dir) 0o700 else 0o600;
            _ = try builtins.volumeOp(sh, .{ .op = .chmod, .path = path, .start = mode });
        }
        try sh.print(1, "{s}\n", .{path});
        return 0;
    }
    return fail(
        sh,
        "mktemp",
        1,
        "failed to create file via template \u{2018}{s}\u{2019}: File exists",
        .{template},
    );
}

const DuOptions = struct {
    all: bool = false,
    total: bool = false,
    human: bool = false,
    apparent: bool = false,
    bytes: bool = false,
    links: bool = false,
    depth: ?u32 = null,
    exclude: std.ArrayList(Bytes) = .empty,
};

/// `du [-acbhkls] [-d N] [--apparent-size] [--exclude=PAT] [FILE...]`. Usage counts 4 KiB
/// blocks per file and directory, apparent sizes count bytes, and BSD's -A is GNU's
/// `--apparent-size` (D016).
pub fn du(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var o: DuOptions = .{};
    var names: std.ArrayList(Bytes) = .empty;
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.startsWith(u8, arg, "--max-depth=")) {
            o.depth = std.fmt.parseInt(u32, arg[12..], 10) catch 0;
        } else if (std.mem.startsWith(u8, arg, "--exclude=")) {
            try o.exclude.append(a, arg[10..]);
        } else if (eql(arg, "--apparent-size")) {
            o.apparent = true;
        } else if (arg.len >= 2 and arg[0] == '-') {
            for (arg[1..], 1..) |c, k| switch (c) {
                'a' => o.all = true,
                'c' => o.total = true,
                'h' => o.human = true,
                'k' => {},
                'l' => o.links = true,
                's' => o.depth = 0,
                'A' => o.apparent = true,
                'b' => {
                    o.bytes = true;
                    o.apparent = true;
                },
                'd' => {
                    const v = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
                        i += 1;
                        break :blk if (i < argv.len) argv[i] else "0";
                    };
                    o.depth = std.fmt.parseInt(u32, v, 10) catch 0;
                    break;
                },
                else => return usage(sh, "du", "invalid option -- '{c}'", .{c}),
            };
        } else try names.append(a, arg);
    }
    if (names.items.len == 0) try names.append(a, ".");
    var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
    var status: u8 = 0;
    var sum: u64 = 0;
    for (names.items) |name| {
        if (sh.lstat(a, name) == null) {
            status = fail(sh, "du", 1, "cannot access '{s}': No such file or directory", .{name});
            continue;
        }
        sum += try duTree(sh, &o, &seen, name);
    }
    if (o.total) try duLine(sh, &o, sum, "total");
    return status;
}

/// One entry's own usage: blocks or bytes, and zero for a second name of a hard link.
fn duOwn(
    sh: *Shell,
    o: *const DuOptions,
    seen: *std.AutoHashMapUnmanaged(u64, void),
    st: files.Reply,
) Error!u64 {
    assert(st.meta.mode != 0);
    if (!st.whole and st.meta.nlink > 1 and !o.links) {
        const key = std.hash.Wyhash.hash(0, std.mem.asBytes(&st.meta));
        if ((try seen.getOrPut(sh.alloc(), key)).found_existing) return 0;
    }
    if (o.apparent) return if (st.whole) 0 else st.count;
    assert(!o.apparent);
    return blocks(if (st.whole) 4096 else st.count) * 512;
}

/// Walks a tree after its entries, printing each directory, and each file with `-a`, down
/// to the depth `-d` allows. Returns the tree's total.
fn duTree(
    sh: *Shell,
    o: *const DuOptions,
    seen: *std.AutoHashMapUnmanaged(u64, void),
    root: Bytes,
) Error!u64 {
    assert(root.len <= max_len);
    assert(seen.count() <= max_len);
    const a = sh.alloc();
    const Frame = struct { path: Bytes, depth: u32, names: []const Bytes, next: u32, sum: u64 };
    var stack: std.ArrayList(Frame) = .empty;
    const top = sh.lstat(a, root).?;
    if (!top.whole) {
        const own = try duOwn(sh, o, seen, top);
        try duLine(sh, o, own, root);
        return own;
    }
    try stack.append(
        a,
        .{
            .path = root,
            .depth = 0,
            .names = try sh.listDir(a, root),
            .next = 0,
            .sum = try duOwn(sh, o, seen, top),
        },
    );
    var steps: u32 = 0;
    while (stack.items.len > 0) : (steps += 1) {
        if (steps >= max_steps * 256) return error.Limit;
        const f = &stack.items[stack.items.len - 1];
        if (f.next >= f.names.len) {
            const done = stack.pop().?;
            if (o.depth == null or done.depth <= o.depth.?) try duLine(sh, o, done.sum, done.path);
            if (stack.items.len == 0) return done.sum;
            stack.items[stack.items.len - 1].sum += done.sum;
            continue;
        }
        const name = f.names[f.next];
        f.next += 1;
        if (try excluded(a, o, name)) continue;
        const path = try a.print("{s}/{s}", .{ std.mem.trimEnd(u8, f.path, "/"), name });
        const st = sh.lstat(a, path) orelse continue;
        const own = try duOwn(sh, o, seen, st);
        if (st.whole) {
            const depth = f.depth + 1;
            try stack.append(
                a,
                .{
                    .path = path,
                    .depth = depth,
                    .names = try sh.listDir(a, path),
                    .next = 0,
                    .sum = own,
                },
            );
            continue;
        }
        f.sum += own;
        if (o.all and (o.depth == null or f.depth + 1 <= o.depth.?)) try duLine(sh, o, own, path);
    }
    unreachable;
}

fn excluded(a: Allocator, o: *const DuOptions, name: Bytes) Error!bool {
    assert(name.len > 0);
    assert(o.exclude.items.len <= max_len);
    const glob = @import("glob.zig");
    for (o.exclude.items) |p| if (try glob.matches(
        a,
        try glob.compile(a, p, null, false),
        name,
        false,
    ))
        return true;
    return false;
}

fn duLine(sh: *Shell, o: *const DuOptions, n: u64, name: Bytes) Error!void {
    assert(name.len <= max_len);
    assert(n <= std.math.maxInt(u64));
    const a = sh.alloc();
    const text = if (o.bytes) try a.print(
        "{d}",
        .{n},
    ) else if (o.human) try humanSize(a, n) else try a.print(
        "{d}",
        .{(n + 1023) / 1024},
    );
    try sh.print(1, "{s}\t{s}\n", .{ text, name });
}

/// `-h`: 1024-based units with one decimal below ten, rounded up, as GNU prints them.
fn humanSize(a: Allocator, n: u64) Error!Bytes {
    assert(n <= std.math.maxInt(u64) / 16);
    assert(n / 1024 <= n);
    if (n < 1024) return a.print("{d}", .{n});
    const units = "KMGTPE";
    var unit: u32 = 0;
    var scale: u64 = 1024;
    while (n >= scale * 1024 and unit + 1 < units.len) : (unit += 1) scale *= 1024;
    const tenths = (n * 10 + scale - 1) / scale;
    if (tenths < 100) return a.print("{d}.{d}{c}", .{ tenths / 10, tenths % 10, units[unit] });
    return a.print("{d}{c}", .{ (n + scale - 1) / scale, units[unit] });
}
