//! The `fd` command, as fd 10.5.1 behaves when its output is not a terminal: a regex or
//! glob on each name below the search paths, the ignore rules of `walk.zig`, and results
//! in path order with a `/` after each directory. Commands from `-x` and `-X` run in a
//! nested shell on the same volume. Symbolic links stay names of their own unless `-L`
//! follows them. The volume keeps no times, so the time filters match nothing.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice a command holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const interp = @import("interp.zig");
const regex = @import("regex.zig");
const walk = @import("walk.zig");
const texts = @import("texts.zig");
const lscolors = @import("lscolors.zig");
const meta = @import("meta.zig");
const Shell = interp.Shell;
const Error = interp.Error;

const Options = struct {
    patterns: std.ArrayList(Bytes) = .empty,
    paths: std.ArrayList(Bytes) = .empty,
    glob: bool = false,
    fixed: bool = false,
    full: bool = false,
    case: enum { smart, sensitive, insensitive } = .smart,
    types: std.ArrayList(u8) = .empty,
    exts: std.ArrayList(Bytes) = .empty,
    min_depth: u32 = 0,
    excludes: std.ArrayList(Bytes) = .empty,
    prune: bool = false,
    contain: ?Bytes = null,
    sizes: std.ArrayList(Size) = .empty,
    print0: bool = false,
    format: ?Bytes = null,
    exec: std.ArrayList([]const Bytes) = .empty,
    batch: ?[]const Bytes = null,
    base: ?Bytes = null,
    separator: ?Bytes = null,
    strip: ?bool = null,
    absolute: bool = false,
    quiet: bool = false,
    exact_depth: bool = false,
    before: bool = false,
    max_depth: bool = false,
    walk: walk.Options = .{ .own = ".fdignore", .dirs = true },
    extra: std.ArrayList(Bytes) = .empty,
    /// `--color=always`. The shell's output is no terminal, so `auto` never colors.
    color: bool = false,
};

const Size = struct { op: enum { at_least, at_most, exactly }, bytes: u64 };

/// One result: the path it prints as and whether it names a directory.
const Hit = struct { path: Bytes, dir: bool };

/// Reports a usage error as clap words it. Returns status 2.
fn clap(sh: *Shell, comptime fmt: []const u8, args: anytype, usage: ?Bytes) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    const head = a.print("error: " ++ fmt ++ "\n\n", args) catch return 2;
    const tail = if (usage) |u| a.print("Usage: {s}\n\n", .{u}) catch "" else "";
    sh.write(2, head) catch {};
    sh.write(2, tail) catch {};
    sh.write(2, "For more information, try '--help'.\n") catch {};
    return 2;
}

fn fail(sh: *Shell, comptime fmt: []const u8, args: anytype) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const text = sh.alloc().print("[fd error]: " ++ fmt ++ "\n", args) catch return 1;
    sh.write(2, text) catch {};
    return 1;
}

fn sizeArg(text: Bytes) ?Size {
    assert(text.len <= max_len);
    if (text.len < 2) return null;
    assert(text.len >= 2);
    var s: Size = .{ .op = .exactly, .bytes = 0 };
    var t = text;
    if (t[0] == '+' or t[0] == '-') {
        s.op = if (t[0] == '+') .at_least else .at_most;
        t = t[1..];
    }
    var k: u32 = 0;
    while (k < t.len and std.ascii.isDigit(t[k])) k += 1;
    if (k == 0 or k == t.len) return null;
    const n = std.fmt.parseInt(u64, t[0..k], 10) catch return null;
    assert(k < t.len);
    const units = [_]struct { u: Bytes, m: u64 }{
        .{ .u = "b", .m = 1 },        .{ .u = "k", .m = 1000 },
        .{ .u = "m", .m = 1000_000 }, .{ .u = "g", .m = 1000_000_000 },
        .{ .u = "ki", .m = 1024 },    .{ .u = "mi", .m = 1 << 20 },
        .{ .u = "gi", .m = 1 << 30 },
    };
    for (units) |u| if (std.ascii.eqlIgnoreCase(t[k..], u.u)) {
        s.bytes = n * u.m;
        return s;
    };
    return null;
}

/// Applies a flag that takes a value. Returns an exit status on a bad value.
fn valued(sh: *Shell, a: Allocator, o: *Options, name: Bytes, v: Bytes) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const eql = std.mem.eql;
    if (eql(u8, name, "type")) {
        // Each type is its first letter, except `executable`, which `x` names.
        const t: u8 = if (eql(u8, v, "executable")) 'x' else if (v.len > 0) v[0] else 0;
        if (std.mem.findScalar(
            u8,
            "fdlxespbc",
            t,
        ) == null) return clap(sh, "invalid value '{s}' " ++
            "for '--type <filetype>'\n  [possible values: file, directory, symlink, " ++
            "block-device, char-device, executable, empty, socket, pipe]", .{v}, null);
        try o.types.append(a, t);
        assert(o.types.items.len > 0);
    } else if (eql(u8, name, "extension")) {
        try o.exts.append(a, if (v.len > 0 and v[0] == '.') v[1..] else v);
    } else if (eql(u8, name, "max-depth") or eql(u8, name, "min-depth") or eql(
        u8,
        name,
        "exact-depth",
    )) {
        const n = std.fmt.parseInt(u32, v, 10) catch return clap(sh, "invalid value '{s}' for " ++
            "'--{s} <depth>': invalid digit found in string", .{ v, name }, null);
        if (name[1] == 'x') o.exact_depth = true;
        if (name[1] == 'a') o.max_depth = true;
        if (name[1] != 'i') o.walk.max_depth = n;
        if (name[1] != 'a') o.min_depth = n;
    } else if (eql(u8, name, "exclude")) {
        try o.excludes.append(a, v);
    } else if (eql(u8, name, "ignore-contain")) {
        o.contain = v;
    } else if (eql(u8, name, "size")) {
        try o.sizes.append(a, sizeArg(v) orelse return clap(sh, "invalid value '{s}' for " ++
            "'--size <size>': '{s}' is not a valid size constraint. See 'fd --help'.", .{
            v,
            v,
        }, null));
    } else if (eql(u8, name, "format")) {
        o.format = v;
    } else if (eql(u8, name, "base-directory")) {
        o.base = v;
    } else if (eql(u8, name, "search-path")) {
        try o.paths.append(a, v);
    } else if (eql(u8, name, "path-separator")) {
        o.separator = v;
    } else if (eql(u8, name, "ignore-file")) {
        try o.extra.append(a, v);
    } else if (eql(u8, name, "and")) {
        try o.patterns.append(a, v);
    } else if (eql(u8, name, "changed-before") or eql(u8, name, "older")) {
        // Every file on the volume reads as changed now, so none changed before a time.
        o.before = true;
    } else if (eql(u8, name, "strip-cwd-prefix")) {
        o.strip = !eql(u8, v, "never");
    } else if (eql(u8, name, "color")) {
        o.color = eql(u8, v, "always");
    }
    return null;
}

fn flag(o: *Options, name: Bytes) bool {
    assert(o.patterns.items.len <= max_len);
    assert(o.paths.items.len <= max_len);
    const eql = std.mem.eql;
    if (eql(u8, name, "hidden")) o.walk.hidden = true else if (eql(u8, name, "no-hidden")) {
        o.walk.hidden = false;
    } else if (eql(u8, name, "no-ignore")) noIgnore(o, true) else if (eql(u8, name, "ignore")) {
        noIgnore(o, false);
    } else if (eql(u8, name, "unrestricted")) {
        o.walk.hidden = true;
        noIgnore(o, true);
    } else if (eql(u8, name, "no-ignore-vcs")) o.walk.vcs = false else if (eql(
        u8,
        name,
        "no-ignore-parent",
    )) {
        o.walk.parent = false;
    } else if (eql(
        u8,
        name,
        "no-require-git",
    )) o.walk.require_git = false else if (eql(u8, name, "case-sensitive")) {
        o.case = .sensitive;
    } else if (eql(u8, name, "ignore-case")) o.case = .insensitive else if (eql(u8, name, "glob")) {
        o.glob = true;
    } else if (eql(u8, name, "regex")) o.glob = false else if (eql(u8, name, "fixed-strings")) {
        o.fixed = true;
    } else if (eql(u8, name, "full-path")) o.full = true else if (eql(u8, name, "print0")) {
        o.print0 = true;
    } else if (eql(u8, name, "prune")) o.prune = true else if (eql(u8, name, "absolute-path")) {
        o.absolute = true;
    } else if (eql(u8, name, "quiet") or eql(u8, name, "has-results")) o.quiet = true else if (eql(
        u8,
        name,
        "strip-cwd-prefix",
    )) {
        o.strip = true;
    } else if (eql(u8, name, "follow") or eql(u8, name, "no-follow")) {
        o.walk.follow = name[0] == 'f';
    } else return eql(u8, name, "one-file-system");
    return true;
}

fn noIgnore(o: *Options, off: bool) void {
    assert(o.patterns.items.len <= max_len);
    assert(o.paths.items.len <= max_len);
    o.walk.vcs = !off;
    o.walk.dot = !off;
    o.walk.parent = !off;
}

fn shortName(c: u8) Bytes {
    return switch (c) {
        'H' => "hidden",
        'I' => "no-ignore",
        'u' => "unrestricted",
        's' => "case-sensitive",
        'i' => "ignore-case",
        'g' => "glob",
        'F' => "fixed-strings",
        'p' => "full-path",
        '0' => "print0",
        'a' => "absolute-path",
        'q' => "quiet",
        'L' => "follow",
        't' => "type",
        'e' => "extension",
        'd' => "max-depth",
        'E' => "exclude",
        'S' => "size",
        'C' => "base-directory",
        'c' => "color",
        'j' => "threads",
        else => "",
    };
}

fn takesValue(name: Bytes) bool {
    assert(name.len > 0);
    assert(name.len <= max_len);
    const names = [_]Bytes{
        "type",        "extension",      "max-depth",      "min-depth",   "exact-depth",
        "exclude",     "ignore-contain", "size",           "format",      "base-directory",
        "search-path", "path-separator", "ignore-file",    "and",         "color",
        "threads",     "changed-within", "changed-before", "max-results", "owner",
        "newer",       "older",
    };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Reads a command after `-x` or `-X` up to `;` or the end.
fn command(argv: []const Bytes, i: *u32) []const Bytes {
    assert(argv.len <= max_len);
    const start = i.* + 1;
    var end = start;
    while (end < argv.len and !std.mem.eql(u8, argv[end], ";")) end += 1;
    i.* = end;
    assert(end >= start);
    return argv[start..end];
}

fn parseArgs(sh: *Shell, a: Allocator, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var positional: std.ArrayList(Bytes) = .empty;
    var i: u32 = 1;
    var dashdash = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (dashdash or arg.len < 2 or arg[0] != '-') {
            try positional.append(a, arg);
            assert(positional.items.len > 0);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            dashdash = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "-x") or std.mem.eql(u8, arg, "--exec")) {
            const cmd = command(argv, &i);
            if (cmd.len == 0) return clap(sh, "a value is required for '--exec <cmd>...' but " ++
                "none was supplied", .{}, null);
            try o.exec.append(a, cmd);
            continue;
        }
        if (std.mem.eql(u8, arg, "-X") or std.mem.eql(u8, arg, "--exec-batch")) {
            o.batch = command(argv, &i);
            continue;
        }
        if (try option(sh, a, o, argv, &i)) |status| return status;
    }
    if (o.paths.items.len == 0 and positional.items.len > 1) try o.paths.appendSlice(
        a,
        positional.items[1..],
    );
    if (positional.items.len > 0) try o.patterns.insert(a, 0, positional.items[0]);
    return null;
}

fn option(sh: *Shell, a: Allocator, o: *Options, argv: []const Bytes, i: *u32) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const arg = argv[i.*];
    if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
        try texts.write(sh, if (arg.len == 2) texts.fd_short else texts.fd_long);
        return 0;
    }
    if (std.mem.eql(u8, arg, "-V")) {
        try sh.write(1, "fd 10.5.1\n");
        return 0;
    }
    if (arg[1] != '-') {
        var k: u32 = 1;
        while (k < arg.len) : (k += 1) {
            const name = shortName(arg[k]);
            if (name.len == 0) return fail(sh, "unexpected argument '-{c}' found", .{arg[k]});
            if (!takesValue(name)) {
                if (!flag(o, name)) return fail(sh, "unexpected argument '-{c}' found", .{arg[k]});
                continue;
            }
            const v = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
                if (i.* + 1 >= argv.len) return fail(
                    sh,
                    "a value is required for '-{c}' but none was supplied",
                    .{arg[k]},
                );
                i.* += 1;
                break :blk argv[i.*];
            };
            return valued(sh, a, o, name, v);
        }
        return null;
    }
    const eq = std.mem.findScalar(u8, arg, '=');
    const name = arg[2 .. eq orelse arg.len];
    assert(name.len + 2 <= arg.len);
    if (std.mem.eql(u8, name, "version")) {
        try sh.write(1, "fd 10.5.1\n");
        return 0;
    }
    if (std.mem.eql(u8, name, "strip-cwd-prefix")) {
        o.strip = if (eq) |e| !std.mem.eql(u8, arg[e + 1 ..], "never") else true;
        return null;
    }
    if (!takesValue(name)) {
        if (flag(o, name)) return null;
        if (std.mem.eql(u8, name, "exact")) return null;
        return fail(sh, "unexpected argument '--{s}' found", .{name});
    }
    const v = if (eq) |e| arg[e + 1 ..] else blk: {
        if (i.* + 1 >= argv.len) return clap(sh, "a value is required for '--{s} <{s}>' but " ++
            "none was supplied", .{
            name,
            if (std.mem.eql(u8, name, "and")) "pattern" else name,
        }, null);
        i.* += 1;
        break :blk argv[i.*];
    };
    return valued(sh, a, o, name, v);
}

fn hasUpper(p: Bytes) bool {
    assert(p.len <= max_len);
    var i: u32 = 0;
    while (i < p.len) : (i += 1) {
        if (p[i] == '\\') {
            i += 1;
            continue;
        }
        if (std.ascii.isUpper(p[i])) return true;
    }
    return false;
}

/// Compiles one pattern, a regex, a glob or a fixed string.
fn compile(a: Allocator, o: *const Options, p: Bytes) regex.Error!regex.Regex {
    assert(p.len <= max_len);
    assert(o.patterns.items.len <= max_len);
    assert(o.paths.items.len <= max_len);
    const fold = switch (o.case) {
        .sensitive => false,
        .insensitive => true,
        .smart => !hasUpper(p),
    };
    var out: std.ArrayList(u8) = .empty;
    if (o.glob) {
        try out.append(a, '^');
        if (o.full) try out.appendSlice(a, "(.*/)?");
        try walk.globRegex(a, &out, p);
        try out.append(a, '$');
    } else if (o.fixed) {
        for (p) |c| {
            if (std.mem.findScalar(u8, ".^$+()|{}[]\\*?", c) != null) try out.append(a, '\\');
            try out.append(a, c);
        }
    } else {
        var text = p;
        var inline_fold = false;
        if (std.mem.startsWith(u8, text, "(?i)")) {
            text = text[4..];
            inline_fold = true;
        }
        var i: u32 = 0;
        while (i < text.len) : (i += 1) {
            if (text[i] == '\\' and i + 1 < text.len and text[i + 1] == 'd') {
                try out.appendSlice(a, "[0-9]");
                i += 1;
            } else try out.append(a, text[i]);
        }
        return regex.compile(a, out.items, fold or inline_fold);
    }
    return regex.compile(a, out.items, fold);
}

/// Orders paths as fd does, component by component: `/` sorts before every other byte.
fn pathLess(_: void, x: Hit, y: Hit) bool {
    const n = @min(x.path.len, y.path.len);
    assert(n <= x.path.len);
    assert(n <= y.path.len);
    for (x.path[0..n], y.path[0..n]) |p, q| {
        if (p == q) continue;
        if (p == '/') return true;
        if (q == '/') return false;
        return p < q;
    }
    return x.path.len < y.path.len;
}

const Compiled = struct { patterns: []const regex.Regex, excludes: []const regex.Regex };

fn basename(p: Bytes) Bytes {
    assert(p.len <= max_len);
    const t = std.mem.trimEnd(u8, p, "/");
    assert(t.len <= p.len);
    return if (std.mem.findScalarLast(u8, t, '/')) |k| t[k + 1 ..] else t;
}

fn dirname(p: Bytes) Bytes {
    assert(p.len <= max_len);
    const k = std.mem.findScalarLast(u8, p, '/') orelse return ".";
    assert(k < p.len);
    return if (k == 0) "/" else p[0..k];
}

fn stem(p: Bytes) Bytes {
    assert(p.len <= max_len);
    const k = std.mem.findScalarLast(u8, p, '.') orelse return p;
    assert(k < p.len);
    const slash = std.mem.findScalarLast(u8, p, '/');
    if (slash != null and k < slash.?) return p;
    if (k == 0 or (slash != null and k == slash.? + 1)) return p;
    return p[0..k];
}

/// Reports whether one walked entry passes the filters. `rel` is its path below the root.
fn passes(
    sh: *Shell,
    a: Allocator,
    o: *const Options,
    c: Compiled,
    e: walk.Entry,
    abs: Bytes,
) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (e.depth < o.min_depth) return false;
    assert(e.depth >= o.min_depth);
    const name = basename(e.path);
    if (o.types.items.len > 0 and !try typed(sh, a, o.types.items, e, abs)) return false;
    if (o.exts.items.len > 0) {
        const ok = for (o.exts.items) |x| {
            if (name.len > x.len + 1 and name[name.len - x.len - 1] == '.' and
                std.ascii.eqlIgnoreCase(name[name.len - x.len ..], x)) break true;
        } else false;
        if (!ok) return false;
    }
    if (o.sizes.items.len > 0) {
        if (e.dir) return false;
        const data: Bytes = sh.readPath(a, abs) catch "";
        const n = data.len;
        for (o.sizes.items) |s| switch (s.op) {
            .at_least => if (n < s.bytes) return false,
            .at_most => if (n > s.bytes) return false,
            .exactly => if (n != s.bytes) return false,
        };
    }
    const subject = if (o.full) abs else name;
    for (c.patterns) |re| if (try regex.search(a, re, subject) == null) return false;
    return true;
}

/// Whether an entry has one of the types, and is empty when `e` is among them, since fd
/// takes `--type empty` as a filter on the other types.
fn typed(sh: *Shell, a: Allocator, types: []const u8, e: walk.Entry, abs: Bytes) Error!bool {
    assert(types.len > 0);
    assert(abs.len > 0);
    var any = false;
    var others = false;
    for (types) |t| {
        if (t != 'e') others = true;
        switch (t) {
            'f' => any = any or (!e.dir and !e.link),
            'd' => any = any or e.dir,
            'l' => any = any or e.link,
            'x' => any = any or (!e.dir and !e.link and executable(sh, a, abs)),
            else => {},
        }
    }
    if (others and !any) return false;
    if (std.mem.findScalar(u8, types, 'e') == null) return true;
    if (e.link) return false;
    if (e.dir) return (try sh.listDir(a, abs)).len == 0;
    const data: Bytes = sh.readPath(a, abs) catch "";
    return data.len == 0;
}

/// Whether a file has an execute bit, as fd's `--type executable` checks.
fn executable(sh: *Shell, a: Allocator, abs: Bytes) bool {
    assert(abs.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const st = sh.stat(a, abs) orelse return false;
    return st.meta.mode & 0o111 != 0;
}

fn excluded(a: Allocator, c: Compiled, rel: Bytes) Error!bool {
    assert(c.excludes.len <= max_len);
    assert(rel.len <= max_len);
    for (c.excludes) |re| {
        if (try regex.search(a, re, rel) != null) return true;
        var end = rel.len;
        for (0..rel.len) |_| {
            end = std.mem.findScalarLast(u8, rel[0..end], '/') orelse break;
            if (try regex.search(a, re, rel[0..end]) != null) return true;
        }
    }
    return false;
}

/// Walks one search path and appends the results that pass.
fn search(
    sh: *Shell,
    a: Allocator,
    o: *const Options,
    c: Compiled,
    root: Bytes,
    shown: Bytes,
    out: *std.ArrayList(Hit),
) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var entries: std.ArrayList(walk.Entry) = .empty;
    try walk.walk(sh, a, root, shown, &o.walk, &entries);
    const skip = if (shown.len == 0) 0 else shown.len + @intFromBool(shown[shown.len - 1] != '/');
    var pruned: ?Bytes = null;
    var contained: ?Bytes = null;
    for (entries.items) |e| {
        const rel = e.path[@min(skip, e.path.len)..];
        assert(rel.len <= e.path.len);
        if (pruned) |p| if (std.mem.startsWith(u8, e.path, p)) continue;
        if (contained) |p| if (std.mem.startsWith(u8, e.path, p)) continue;
        if (try excluded(a, c, rel)) continue;
        const abs = try sh.resolve(
            a,
            try std.mem.concat(a, u8, &.{ root, if (root.len > 0) "/" else "", rel }),
        );
        if (o.contain) |name| if (e.dir and sh.exists(
            a,
            try std.mem.concat(a, u8, &.{ abs, "/", name }),
        )) {
            contained = try std.mem.concat(a, u8, &.{ e.path, "/" });
            continue;
        };
        if (!try passes(sh, a, o, c, e, abs)) continue;
        try out.append(a, .{ .path = e.path, .dir = e.dir });
        if (o.prune and e.dir) pruned = try std.mem.concat(a, u8, &.{ e.path, "/" });
    }
}

/// Replaces fd's placeholders in one argument. Returns null when it has none.
fn placeholders(a: Allocator, arg: Bytes, path: Bytes) Allocator.Error!?Bytes {
    assert(arg.len <= max_len);
    assert(path.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    var any = false;
    var i: u32 = 0;
    const forms = [_]Bytes{ "{/.}", "{//}", "{/}", "{.}", "{}" };
    outer: while (i < arg.len) {
        for (forms) |f| if (std.mem.startsWith(u8, arg[i..], f)) {
            any = true;
            const v = switch (f[1]) {
                '/' => if (f.len == 4 and f[2] == '.') stem(
                    basename(path),
                ) else if (f.len == 4) dirname(path) else basename(path),
                '.' => blk: {
                    const t = stem(path);
                    break :blk if (std.mem.startsWith(u8, t, "./")) t[2..] else t;
                },
                else => path,
            };
            try out.appendSlice(a, v);
            assert(out.items.len >= v.len);
            i += @intCast(f.len);
            continue :outer;
        };
        try out.append(a, arg[i]);
        i += 1;
    }
    return if (any) out.items else null;
}

fn quote(a: Allocator, out: *std.ArrayList(u8), arg: Bytes) Allocator.Error!void {
    assert(arg.len <= max_len);
    try out.append(a, '\'');
    assert(out.items.len > 0);
    for (arg) |ch| {
        if (ch == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, ch);
    }
    try out.appendSlice(a, "' ");
}

/// Runs one command line in a nested shell. Returns its status, 1 for a missing command.
fn run(sh: *Shell, a: Allocator, o: *const Options, argv: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var line: std.ArrayList(u8) = .empty;
    if (o.base) |b| {
        try line.appendSlice(a, "cd ");
        try quote(a, &line, b);
        try line.appendSlice(a, "&& ");
    }
    for (argv) |arg| try quote(a, &line, arg);
    const r = try sh.runSync(a, line.items, "");
    if (r.status == 127 and std.mem.find(u8, r.stderr, "command not found") != null) {
        return fail(sh, "Command not found: \"{s}\"", .{argv[0]});
    }
    try sh.write(1, r.stdout);
    try sh.write(2, r.stderr);
    return r.status;
}

fn execEach(sh: *Shell, a: Allocator, o: *const Options, hits: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var status: u8 = 0;
    for (hits) |path| for (o.exec.items) |cmd| {
        var argv: std.ArrayList(Bytes) = .empty;
        var any = false;
        for (cmd) |arg| {
            const v = try placeholders(a, arg, path);
            any = any or v != null;
            try argv.append(a, v orelse arg);
            assert(argv.items.len > 0);
        }
        if (!any) try argv.append(a, path);
        if (try run(sh, a, o, argv.items) != 0) status = 1;
        if (o.print0) try sh.write(1, "\x00");
    };
    return status;
}

fn execBatch(sh: *Shell, a: Allocator, o: *const Options, hits: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (hits.len == 0) return 0;
    assert(hits.len != 0);
    const cmd = o.batch.?;
    var argv: std.ArrayList(Bytes) = .empty;
    var any = false;
    for (cmd) |arg| {
        if ((try placeholders(a, arg, "")) == null) {
            try argv.append(a, arg);
            continue;
        }
        any = true;
        for (hits) |p| try argv.append(a, (try placeholders(a, arg, p)).?);
    }
    if (!any) try argv.appendSlice(a, hits);
    return if (try run(sh, a, o, argv.items) != 0) 1 else 0;
}

/// Expands a `--format` template: `{{` and `}}` are literal braces, and a placeholder that
/// a `}` follows stays literal, as fd 10.5.1's template parser leaves it.
fn formatted(a: Allocator, f: Bytes, path: Bytes) Allocator.Error!Bytes {
    assert(f.len <= max_len);
    assert(path.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < f.len) {
        if (std.mem.startsWith(u8, f[i..], "{{") or std.mem.startsWith(u8, f[i..], "}}")) {
            try out.append(a, f[i]);
            assert(out.items.len > 0);
            i += 2;
            continue;
        }
        const close = std.mem.findScalarPos(u8, f, i, '}');
        if (f[i] == '{' and close != null) {
            const token = f[i .. close.? + 1];
            const followed = close.? + 1 < f.len and f[close.? + 1] == '}';
            if (!followed) if (try placeholders(a, token, path)) |v| {
                try out.appendSlice(a, v);
                i = @intCast(close.? + 1);
                continue;
            };
        }
        try out.append(a, f[i]);
        i += 1;
    }
    return out.items;
}

/// Returns the text one result prints as.
fn display(a: Allocator, o: *const Options, h: Hit, implicit: bool) Allocator.Error!Bytes {
    assert(o.patterns.items.len <= max_len);
    assert(o.paths.items.len <= max_len);
    var p = h.path;
    if (implicit and (p.len > 0 and p[0] == '-')) p = try std.mem.concat(a, u8, &.{ "./", p });
    const keep = o.strip == false or (o.strip == null and o.print0);
    if (keep and implicit and !std.mem.startsWith(u8, p, "./")) p = try std.mem.concat(
        a,
        u8,
        &.{ "./", p },
    );
    if (h.dir) p = try std.mem.concat(a, u8, &.{ p, "/" });
    if (o.separator) |sep| {
        var out: std.ArrayList(u8) = .empty;
        for (p) |ch| if (ch == '/') try out.appendSlice(a, sep) else try out.append(a, ch);
        p = out.items;
    }
    return p;
}

/// Appends a result as fd's print_entry_colorized does: the parent in the directory style,
/// the name in its own style, and a directory's trailing slash in the directory style.
fn colored(
    sh: *Shell,
    out: *std.ArrayList(u8),
    c: *const lscolors.Colors,
    text: Bytes,
    h: Hit,
) Error!void {
    assert(text.len > 0);
    assert(out.items.len <= max_len);
    const a = sh.alloc();
    const shown = if (h.dir) text[0 .. text.len - 1] else text;
    const cut = if (std.mem.findScalarLast(u8, shown, '/')) |k| k + 1 else 0;
    const dir_style = c.directory() orelse lscolors.Style{};
    if (cut > 0) {
        try lscolors.prefix(a, out, dir_style);
        try out.appendSlice(a, shown[0..cut]);
        try lscolors.suffix(a, out, dir_style);
    }
    const l = sh.lstat(a, h.path);
    const mode: u32 = if (l) |st| st.meta.mode else 0o100644;
    const dangling = meta.isLink(mode) and sh.stat(a, h.path) == null;
    const style = c.entry(shown[cut..], mode, dangling) orelse lscolors.Style{};
    try lscolors.prefix(a, out, style);
    try out.appendSlice(a, shown[cut..]);
    try lscolors.suffix(a, out, style);
    if (!h.dir) return;
    try lscolors.prefix(a, out, dir_style);
    try out.appendSlice(a, text[text.len - 1 ..]);
    try lscolors.suffix(a, out, dir_style);
}

fn checkPatterns(sh: *Shell, o: *const Options) ?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    for (o.patterns.items) |p| {
        if (!o.full and std.mem.findScalar(u8, p, '/') != null) {
            const text = sh.alloc().print("[fd error]: The search pattern '{s}' contains a " ++
                "path-separation character and will not lead to any search results.\n\n" ++
                "If you want to search for all files inside the '{s}' directory, use a " ++
                "match-all pattern:\n\n  fd . '{s}'\n\nInstead, if you want your pattern to " ++
                "match the full file path, use:\n\n  fd --full-path '{s}'\n", .{
                p,
                p,
                p,
                p,
            }) catch return 1;
            sh.write(2, text) catch {};
            return 1;
        }
        const dotted = std.mem.startsWith(u8, p, "^\\.") or (o.glob and p.len > 0 and p[0] == '.');
        if (dotted and !o.walk.hidden) return fail(sh, "The pattern(s) seems to only match " ++
            "files " ++
            "with a leading dot, but hidden files are filtered by default. Consider adding " ++
            "-H/--hidden to search hidden files as well or adjust your search pattern(s).", .{});
    }
    return null;
}

fn compileAll(sh: *Shell, a: Allocator, o: *const Options) Error!?Compiled {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var pats: std.ArrayList(regex.Regex) = .empty;
    for (o.patterns.items) |p| {
        if (p.len == 0) continue;
        assert(p.len != 0);
        try pats.append(a, compile(a, o, p) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (o.glob) {
                    _ = fail(
                        sh,
                        "error parsing glob '{s}': unclosed character class; missing ']'",
                        .{p},
                    );
                } else regexError(sh, p);
                return null;
            },
        });
    }
    var ex: std.ArrayList(regex.Regex) = .empty;
    // An empty glob matches every path, as the ignore crate reads the `!` fd makes of it.
    for (o.excludes.items) |g| try ex.append(a, (if (g.len > 0)
        walk.compileGlob(a, g, false)
    else
        regex.compile(a, "^", false)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            _ = fail(sh, "Malformed exclude pattern: error parsing glob '!{s}': unclosed " ++
                "character class; missing ']'", .{g});
            return null;
        },
    });
    return .{ .patterns = pats.items, .excludes = ex.items };
}

fn regexError(sh: *Shell, p: Bytes) void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var depth: u32 = 0;
    var first: u32 = 0;
    var k: u32 = 0;
    while (k < p.len) : (k += 1) switch (p[k]) {
        '\\' => k += 1,
        '(' => {
            if (depth == 0) first = k;
            depth += 1;
        },
        ')' => depth -|= 1,
        else => {},
    };
    const what = if (depth > 0) "unclosed group" else "unsupported regex";
    const pad = a.alloc(u8, first) catch return;
    assert(pad.len == first);
    @memset(pad, ' ');
    const text = a.print("[fd error]: regex parse error:\n    {s}\n    {s}^\nerror: {s}\n\n" ++
        "Note: You can search for literal substrings with '--fixed-strings' or literal strings " ++
        "with '--exact' options (instead of a regular expression). Alternatively, you can also " ++
        "use the '--glob' option to match on a glob pattern.\n", .{ p, pad, what }) catch return;
    sh.write(2, text) catch {};
}

/// Reports options that cannot go together. Returns status 2 for the first conflict.
fn conflicts(sh: *Shell, o: *const Options) ?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (o.glob and o.fixed) return clap(sh, "the argument '--glob' cannot be used with " ++
        "'--fixed-strings'", .{}, "fd --glob <pattern> [path]...");
    if (o.exact_depth and o.max_depth) return clap(sh, "the argument '--exact-depth <depth>' " ++
        "cannot be used with '--max-depth <depth>'", .{}, "fd --exact-depth <depth> " ++
        "[pattern] [path]...");
    const batch = o.batch orelse return null;
    const usage = "fd [OPTIONS] [pattern] [path]...";
    if (batch.len > 0 and std.mem.startsWith(
        u8,
        batch[0],
        "{",
    )) return clap(sh, "First argument " ++
        "of --exec-batch must be a fixed executable, not a placeholder", .{}, usage);
    var n: u32 = 0;
    for (batch) |arg| if (std.mem.findScalar(u8, arg, '{') != null) {
        n += 1;
    };
    if (n > 1) return clap(sh, "Only one placeholder allowed for batch commands", .{}, usage);
    return null;
}

/// Runs `fd` with its arguments.
pub fn fd(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    var arena: std.heap.ArenaAllocator = .init(sh.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var o: Options = .{};
    if (try parseArgs(sh, a, argv, &o)) |status| return status;
    if (conflicts(sh, &o)) |status| return status;
    o.walk.extra = o.extra.items;
    for (o.extra.items) |path| if (!sh.exists(a, path)) {
        _ = fail(
            sh,
            "Malformed pattern in custom ignore file. {s}: No such file or directory (os error 2).",
            .{path},
        );
    };
    if (checkPatterns(sh, &o)) |status| return status;
    const c = try compileAll(sh, a, &o) orelse return 1;
    if (o.base) |b| if (!sh.isDir(a, b)) return fail(
        sh,
        "The '--base-directory' path \"{s}\" is not a directory.",
        .{b},
    );
    const base = o.base orelse "";
    var hits: std.ArrayList(Hit) = .empty;
    const implicit = o.paths.items.len == 0;
    if (implicit) try search(sh, a, &o, c, base, "", &hits) else {
        var valid: u32 = 0;
        for (o.paths.items) |p| {
            const root = if (base.len > 0) try std.mem.concat(a, u8, &.{ base, "/", p }) else p;
            if (!sh.isDir(a, root)) {
                _ = fail(sh, "Search path \"{s}\" is not a directory.", .{p});
                continue;
            }
            valid += 1;
            try search(sh, a, &o, c, root, p, &hits);
        }
        if (valid == 0) return fail(sh, "No valid search paths given.", .{});
    }
    std.mem.sort(Hit, hits.items, {}, pathLess);
    return finish(sh, a, &o, hits.items, implicit);
}

fn finish(sh: *Shell, a: Allocator, o: *const Options, hits: []const Hit, implicit: bool) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(o.walk.dirs);
    if (o.quiet) return if (hits.len > 0) 0 else 1;
    if (o.walk.max_depth == 0 or o.before) return 0;
    if (o.exec.items.len > 0 or o.batch != null) {
        var paths: std.ArrayList(Bytes) = .empty;
        for (hits) |h| {
            const p = if (o.absolute) try sh.resolve(
                a,
                h.path,
            ) else if (implicit and o.strip != true)
                try std.mem.concat(a, u8, &.{ "./", h.path })
            else
                h.path;
            try paths.append(a, p);
            assert(paths.items.len > 0);
        }
        if (o.batch != null) return execBatch(sh, a, o, paths.items);
        return execEach(sh, a, o, paths.items);
    }
    var out: std.ArrayList(u8) = .empty;
    const colors: ?lscolors.Colors = if (o.color) try lscolors.Colors.parse(
        a,
        sh.scalar("LS_COLORS") orelse lscolors.fd_default,
    ) else null;
    for (hits) |h| {
        if (o.format == null and !o.absolute) if (colors) |c| {
            try colored(sh, &out, &c, try display(a, o, h, implicit), h);
            try out.append(a, if (o.print0) 0 else '\n');
            continue;
        };
        if (o.format) |f| {
            try out.appendSlice(a, try formatted(a, f, h.path));
        } else if (o.absolute) {
            try out.appendSlice(a, try sh.resolve(a, h.path));
            if (h.dir) try out.append(a, '/');
        } else try out.appendSlice(a, try display(a, o, h, implicit));
        try out.append(a, if (o.print0) 0 else '\n');
    }
    try sh.write(1, out.items);
    if (sh.signal == 13) sh.signal = 0;
    return 0;
}
