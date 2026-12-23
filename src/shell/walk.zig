//! Directory walks with the ignore rules ripgrep 15.2.0 and fd 10.5.1 share through the
//! `ignore` crate (crates/ignore/src/dir.rs and gitignore.rs): hidden names, `.gitignore`
//! and `.git/info/exclude` inside a repository, `.ignore`, the tool's own file, the files
//! of parent directories, and extra files from the command line. A deeper directory's
//! rules decide before a shallower one's, and within a directory the tool's own file, then
//! `.ignore`, then `.gitignore`, then the exclude file. The last rule that matches in a
//! file decides. Globs become the shell's regular expressions, as the `globset` crate
//! turns them into Rust regexes.
//!
//! The walk is a depth-first pass with an explicit stack over names in byte order, so a
//! directory's entries follow it, as `--sort path` orders them.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice a command holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const interp = @import("interp.zig");
const regex = @import("regex.zig");
const Shell = interp.Shell;

pub const Options = struct {
    hidden: bool = false,
    /// `.gitignore` and `.git/info/exclude`.
    vcs: bool = true,
    /// `.ignore` and the tool's own file.
    dot: bool = true,
    parent: bool = true,
    require_git: bool = true,
    /// The tool's own ignore file, such as `.rgignore`.
    own: Bytes = ".rgignore",
    max_depth: ?u32 = null,
    /// Ignore files named on the command line, with rules relative to the working directory.
    extra: []const Bytes = &.{},
    /// Whether to list directories as entries.
    dirs: bool = false,
    /// Whether to follow symbolic links, as `-L` asks. A dangling link stays a link.
    follow: bool = false,
};

/// One walked name. `link` marks a symbolic link the walk did not follow.
pub const Entry = struct { path: Bytes, dir: bool, depth: u32, link: bool = false };

const Rule = struct { re: regex.Regex, negate: bool, dir_only: bool };

/// The rules of one ignore file and the directory they are relative to.
const Matcher = struct { base: Bytes, rules: []const Rule };

const Chain = struct { m: Matcher, next: ?*const Chain };

const Frame = struct {
    abs: Bytes,
    shown: Bytes,
    depth: u32,
    chain: ?*const Chain,
    git: bool,
    dir: bool,
    link: bool = false,
};

/// Appends the regular expression of one glob to `out`: `**` crosses directories, `*` and
/// `?` do not, and braces become alternatives.
pub fn globRegex(a: Allocator, out: *std.ArrayList(u8), glob: Bytes) Allocator.Error!void {
    assert(glob.len <= max_len);
    var i: u32 = 0;
    var braces: u32 = 0;
    var bracket = false;
    while (i < glob.len) : (i += 1) {
        const c = glob[i];
        if (bracket) {
            if (c == ']') bracket = false;
            if (c == '\\' and i + 1 < glob.len) {
                i += 1;
                try out.appendSlice(a, &.{ '\\', glob[i] });
                continue;
            }
            try out.append(a, c);
            assert(out.items.len > 0);
            continue;
        }
        const rest = glob[i..];
        if (std.mem.startsWith(u8, rest, "**/")) {
            try out.appendSlice(a, "(.*/)?");
            i += 2;
        } else if (std.mem.eql(u8, rest, "/**")) {
            try out.appendSlice(a, "(/.*)?");
            i += 2;
        } else if (std.mem.startsWith(u8, rest, "**")) {
            try out.appendSlice(a, ".*");
            i += 1;
        } else switch (c) {
            '*' => try out.appendSlice(a, "[^/]*"),
            '?' => try out.appendSlice(a, "[^/]"),
            '[' => {
                bracket = true;
                try out.append(a, '[');
                if (i + 1 < glob.len and (glob[i + 1] == '!' or glob[i + 1] == '^')) {
                    i += 1;
                    try out.append(a, '^');
                }
                if (i + 1 < glob.len and glob[i + 1] == ']') {
                    i += 1;
                    try out.append(a, ']');
                }
            },
            '{' => {
                braces += 1;
                try out.append(a, '(');
            },
            '}' => try out.appendSlice(a, if (braces > 0) ")" else "\\}"),
            ',' => try out.appendSlice(a, if (braces > 0) "|" else ","),
            '\\' => if (i + 1 < glob.len) {
                i += 1;
                try literal(a, out, glob[i]);
            },
            else => try literal(a, out, c),
        }
        if (c == '}' and braces > 0) braces -= 1;
    }
    assert(braces <= glob.len);
}

fn literal(a: Allocator, out: *std.ArrayList(u8), c: u8) Allocator.Error!void {
    if (std.mem.findScalar(u8, ".^$+()|{}[]\\*?", c) != null) try out.append(a, '\\');
    try out.append(a, c);
    assert(out.items.len > 0);
}

/// Compiles a glob that matches a whole relative path. A glob without a slash matches the
/// last name at any depth.
pub fn compileGlob(a: Allocator, glob: Bytes, fold: bool) regex.Error!regex.Regex {
    assert(glob.len > 0);
    var out: std.ArrayList(u8) = .empty;
    var g = glob;
    const anchored = std.mem.findScalar(u8, g, '/') != null;
    if (g.len > 1 and g[0] == '/') g = g[1..];
    try out.append(a, '^');
    if (!anchored and !std.mem.startsWith(u8, g, "**")) try out.appendSlice(a, "(.*/)?");
    try globRegex(a, &out, g);
    try out.append(a, '$');
    assert(out.items.len > 2);
    return regex.compile(a, out.items, fold);
}

/// Parses the lines of an ignore file. A line that does not compile is skipped.
fn parseRules(a: Allocator, text: Bytes) Allocator.Error![]const Rule {
    assert(text.len <= max_len);
    var rules: std.ArrayList(Rule) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        var line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0 or line[0] == '#') continue;
        while (line.len > 1 and line[line.len - 1] == ' ' and line[line.len - 2] != '\\')
            line = line[0 .. line.len - 1];
        var rule: Rule = .{ .re = undefined, .negate = false, .dir_only = false };
        if (line[0] == '!') {
            rule.negate = true;
            line = line[1..];
        } else if (line[0] == '\\' and line.len > 1 and (line[1] == '!' or line[1] == '#')) {
            line = line[1..];
        }
        if (line.len > 1 and line[line.len - 1] == '/') {
            rule.dir_only = true;
            line = line[0 .. line.len - 1];
        }
        if (line.len == 0) continue;
        assert(line.len != 0);
        rule.re = compileGlob(a, line, false) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        try rules.append(a, rule);
    }
    assert(rules.items.len <= text.len);
    return rules.items;
}

/// Reports whether the rules ignore an absolute path. Returns null when none matches.
fn decide(a: Allocator, chain: ?*const Chain, abs: Bytes, dir: bool) regex.Error!?bool {
    assert(abs.len <= max_len);
    var c = chain;
    for (0..1 << 16) |_| {
        const node = c orelse return null;
        c = node.next;
        const base = node.m.base;
        const under = std.mem.startsWith(u8, abs, base) and abs.len > base.len and
            (base.len == 1 or abs[base.len] == '/');
        if (!under) continue;
        const rel = abs[base.len + @intFromBool(base.len > 1) ..];
        assert(rel.len <= abs.len);
        assert(rel.len < abs.len);
        var k = node.m.rules.len;
        while (k > 0) {
            k -= 1;
            const r = node.m.rules[k];
            if (r.dir_only and !dir) continue;
            if (try regex.search(a, r.re, rel) != null) return !r.negate;
        }
    }
    return null;
}

fn join(a: Allocator, dir: Bytes, name: Bytes) Allocator.Error!Bytes {
    assert(dir.len <= max_len);
    assert(name.len <= max_len);
    if (dir.len == 0) return a.dupe(u8, name);
    if (dir[dir.len - 1] == '/') return std.mem.concat(a, u8, &.{ dir, name });
    return std.mem.concat(a, u8, &.{ dir, "/", name });
}

fn push(a: Allocator, chain: ?*const Chain, m: Matcher) Allocator.Error!?*const Chain {
    if (m.rules.len == 0) return chain;
    const node = try a.create(Chain);
    node.* = .{ .m = m, .next = chain };
    assert(node.m.rules.len > 0);
    assert(node.next == chain);
    return node;
}

/// Adds the ignore files of one directory to the chain, the strongest last so it is first.
/// `names`, the directory's listing when the walk has it, skips the files it lacks.
fn load(
    sh: *Shell,
    a: Allocator,
    chain: ?*const Chain,
    abs: Bytes,
    git: bool,
    o: *const Options,
    names: ?[]const Shell.Named,
) interp.Error!?*const Chain {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var c = chain;
    const ignores: [4]struct { name: Bytes, path: Bytes, on: bool } = .{
        .{ .name = ".git", .path = ".git/info/exclude", .on = o.vcs and git },
        .{ .name = ".gitignore", .path = ".gitignore", .on = o.vcs and git },
        .{ .name = ".ignore", .path = ".ignore", .on = o.dot },
        .{ .name = o.own, .path = o.own, .on = o.dot },
    };
    for (ignores) |file| {
        if (!file.on) continue;
        if (names) |listed| if (!contains(listed, file.name)) continue;
        // A directory fails to read, so one request answers both questions.
        const text = sh.readPath(a, try join(a, abs, file.path)) catch continue;
        c = try push(a, c, .{ .base = abs, .rules = try parseRules(a, text) });
    }
    return c;
}

/// Whether the listing `names` holds `name`.
fn contains(names: []const Shell.Named, name: Bytes) bool {
    assert(name.len > 0);
    assert(names.len <= max_len);
    for (names) |listed| if (std.mem.eql(u8, listed.name, name)) return true;
    return false;
}

fn isRepo(sh: *Shell, a: Allocator, abs: Bytes) interp.Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    return sh.exists(a, try join(a, abs, ".git"));
}

/// Returns the chain for a walk's root: the extra files, then the parents' files from the
/// filesystem root down, and whether the root lies in a repository.
fn rootChain(
    sh: *Shell,
    a: Allocator,
    abs: Bytes,
    o: *const Options,
) interp.Error!struct { chain: ?*const Chain, git: bool } {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var chain: ?*const Chain = null;
    const cwd = try sh.resolve(a, ".");
    for (o.extra) |path| {
        const text = sh.readPath(a, path) catch continue;
        chain = try push(a, chain, .{ .base = cwd, .rules = try parseRules(a, text) });
    }
    var ancestors: std.ArrayList(Bytes) = .empty;
    var dir = abs;
    var git = !o.require_git;
    for (0..4096) |_| {
        if (try isRepo(sh, a, dir)) git = true;
        try ancestors.append(a, dir);
        if (dir.len <= 1) break;
        const slash = std.mem.findScalarLast(u8, dir, '/') orelse break;
        dir = if (slash == 0) "/" else dir[0..slash];
    }
    if (!o.parent) return .{ .chain = chain, .git = git };
    var k = ancestors.items.len;
    assert(k > 0);
    while (k > 1) {
        k -= 1;
        chain = try load(sh, a, chain, ancestors.items[k], git, o, null);
    }
    return .{ .chain = chain, .git = git };
}

/// Walks one root and appends its entries, the root itself left out. `shown` is the path
/// the root prints as, empty for the implicit `./`.
pub fn walk(
    sh: *Shell,
    a: Allocator,
    root: Bytes,
    shown: Bytes,
    o: *const Options,
    out: *std.ArrayList(Entry),
) interp.Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const abs = try sh.resolve(a, if (root.len == 0) "." else root);
    assert(abs.len > 0);
    const start = try rootChain(sh, a, abs, o);
    var stack: std.ArrayList(Frame) = .empty;
    try stack.append(a, .{
        .abs = abs,
        .shown = shown,
        .depth = 0,
        .chain = start.chain,
        .git = start.git,
        .dir = true,
    });
    for (0..1 << 22) |_| {
        const f = stack.pop() orelse return;
        if (f.depth > 0 and (!f.dir or o.dirs)) {
            try out.append(a, .{ .path = f.shown, .dir = f.dir, .depth = f.depth, .link = f.link });
        }
        if (out.items.len > 1 << 20) return error.Limit;
        const deeper = if (o.max_depth) |m| f.depth < m else true;
        if (!f.dir or !deeper) continue;
        const names = try sh.listKinds(a, f.abs);
        // A name the listing lacks is missing, so only a listed `.git` needs the stat.
        const git = f.git or (contains(names, ".git") and try isRepo(sh, a, f.abs));
        const chain = try load(sh, a, f.chain, f.abs, git, o, names);
        var k = names.len;
        while (k > 0) {
            k -= 1;
            const name = names[k].name;
            if (!o.hidden and name[0] == '.') continue;
            const child = try join(a, f.abs, name);
            // The walk takes a link as a name of its own unless it follows links, as the
            // `ignore` crate's WalkBuilder::follow_links decides. The listing's kind answers
            // for any other name, as a directory entry's type does.
            const is_link = names[k].kind == 'l';
            const followed = if (is_link and o.follow) sh.stat(a, child) else null;
            const link = is_link and followed == null;
            const dir = if (followed) |r| r.whole else names[k].kind == 'd';
            const ignored = decide(a, chain, child, dir) catch null;
            if (ignored orelse false) continue;
            try stack.append(a, .{
                .abs = child,
                .shown = try join(a, f.shown, name),
                .depth = f.depth + 1,
                .chain = chain,
                .git = git,
                .dir = dir,
                .link = link,
            });
        }
    }
}
