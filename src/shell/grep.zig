//! The `grep` command, as GNU grep 3.11 behaves: basic, extended and fixed patterns, the
//! selection and output options, context lines, and recursive search over the volume.
//! GNU grep manual, "Invoking grep".
//!
//! Each line of each input is matched against every pattern. Patterns compile once per
//! command into the shell's regular expressions (`regex.zig`), which match leftmost-longest
//! as POSIX requires.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice a command holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const interp = @import("interp.zig");
const regex = @import("regex.zig");
const glob = @import("glob.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

const Syntax = enum { basic, extended, fixed, perl };

/// The options of one `grep` command.
const Options = struct {
    syntax: Syntax = .basic,
    fold: bool = false,
    invert: bool = false,
    word: bool = false,
    line: bool = false,
    count: bool = false,
    list: u8 = 0,
    number: bool = false,
    names: ?bool = null,
    only: bool = false,
    quiet: bool = false,
    silent: bool = false,
    max: ?u64 = null,
    before: u32 = 0,
    after: u32 = 0,
    recursive: bool = false,
    byte_offset: bool = false,
    null_data: bool = false,
    /// The --include and --exclude globs in order, true for an include.
    filters: std.ArrayList(struct { glob: Bytes, include: bool }) = .empty,
    exclude_dir: std.ArrayList(Bytes) = .empty,
    patterns: std.ArrayList(Bytes) = .empty,
    files: std.ArrayList(Bytes) = .empty,
    explicit: bool = false,
    /// Whether a context option came, which turns on group separators.
    context: bool = false,
    text: bool = false,
    skip_binary: bool = false,
    skip_dirs: bool = false,
    group_separator: ?Bytes = "--",
    null_names: bool = false,
    label: Bytes = "(standard input)",
};

fn usage(sh: *Shell) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    write(sh, 2, "Usage: grep [OPTION]... PATTERNS [FILE]...\n" ++
        "Try 'grep --help' for more information.\n");
    return 2;
}

fn write(sh: *Shell, fd: u32, text: Bytes) void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    sh.write(fd, text) catch {};
}

fn number(sh: *Shell, text: Bytes, what: Bytes) ?u32 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    return std.fmt.parseInt(u32, text, 10) catch {
        write(sh, 2, sh.alloc().print("grep: {s}: invalid {s} argument\n", .{ text, what }) catch
            return null);
        return null;
    };
}

/// Reads a long option. Returns false for an unknown one.
fn long(sh: *Shell, o: *Options, arg: Bytes, next: ?Bytes, used: *bool) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const eq = std.mem.findScalar(u8, arg, '=');
    const name = arg[2 .. eq orelse arg.len];
    assert(name.len <= arg.len);
    const value = if (eq) |e| arg[e + 1 ..] else next;
    const flags = [_]struct { n: Bytes, c: u8 }{
        .{ .n = "extended-regexp", .c = 'E' },       .{ .n = "fixed-strings", .c = 'F' },
        .{ .n = "basic-regexp", .c = 'G' },          .{ .n = "ignore-case", .c = 'i' },
        .{ .n = "invert-match", .c = 'v' },          .{ .n = "word-regexp", .c = 'w' },
        .{ .n = "line-regexp", .c = 'x' },           .{ .n = "count", .c = 'c' },
        .{ .n = "files-with-matches", .c = 'l' },    .{ .n = "files-without-match", .c = 'L' },
        .{ .n = "line-number", .c = 'n' },           .{ .n = "with-filename", .c = 'H' },
        .{ .n = "no-filename", .c = 'h' },           .{ .n = "only-matching", .c = 'o' },
        .{ .n = "quiet", .c = 'q' },                 .{ .n = "silent", .c = 'q' },
        .{ .n = "no-messages", .c = 's' },           .{ .n = "recursive", .c = 'r' },
        .{ .n = "dereference-recursive", .c = 'R' }, .{ .n = "text", .c = 'a' },
        .{ .n = "byte-offset", .c = 'b' },           .{ .n = "null-data", .c = 'z' },
        .{ .n = "perl-regexp", .c = 'P' },
    };
    for (flags) |f| if (std.mem.eql(u8, f.n, name)) return flag(o, f.c);
    const ignored = [_]Bytes{ "color", "colour", "line-buffered", "binary-files" };
    for (ignored) |n| if (std.mem.eql(u8, n, name)) return true;
    if (std.mem.eql(u8, name, "no-group-separator")) {
        o.group_separator = null;
        return true;
    }
    if (std.mem.eql(u8, name, "null")) {
        o.null_names = true;
        return true;
    }
    if (eq) |e| {
        if (std.mem.eql(u8, name, "group-separator")) o.group_separator = arg[e + 1 ..];
        if (std.mem.eql(u8, name, "label")) o.label = arg[e + 1 ..];
        if (std.mem.eql(u8, name, "group-separator") or std.mem.eql(u8, name, "label"))
            return true;
    }
    const valued = [_]Bytes{
        "regexp",  "file",    "max-count",   "after-context", "before-context", "context",
        "include", "exclude", "exclude-dir", "directories",
    };
    const known = for (valued) |n| {
        if (std.mem.eql(u8, n, name)) break true;
    } else false;
    if (!known) return false;
    const v = value orelse return false;
    if (eq == null) used.* = true;
    const letters = [_]struct { n: Bytes, c: u8 }{
        .{ .n = "regexp", .c = 'e' },         .{ .n = "file", .c = 'f' },
        .{ .n = "max-count", .c = 'm' },      .{ .n = "after-context", .c = 'A' },
        .{ .n = "before-context", .c = 'B' }, .{ .n = "context", .c = 'C' },
        .{ .n = "directories", .c = 'd' },
    };
    const c: u8 = for (letters) |l| {
        if (std.mem.eql(u8, l.n, name)) break l.c;
    } else 0;
    if (c != 0) return valuedFlag(sh, o, c, v);
    const include = std.mem.eql(u8, name, "include");
    if (include or std.mem.eql(u8, name, "exclude"))
        try o.filters.append(sh.alloc(), .{ .glob = v, .include = include });
    if (std.mem.eql(u8, name, "exclude-dir")) try o.exclude_dir.append(sh.alloc(), v);
    return true;
}

fn flag(o: *Options, c: u8) bool {
    switch (c) {
        'E' => o.syntax = .extended,
        'P' => o.syntax = .perl,
        'F' => o.syntax = .fixed,
        'G' => o.syntax = .basic,
        'i', 'y' => o.fold = true,
        'v' => o.invert = true,
        'w' => o.word = true,
        'x' => o.line = true,
        'c' => o.count = true,
        'l', 'L' => o.list = c,
        'n' => o.number = true,
        'H' => o.names = true,
        'h' => o.names = false,
        'o' => o.only = true,
        'q' => o.quiet = true,
        's' => o.silent = true,
        'r', 'R' => o.recursive = true,
        'b' => o.byte_offset = true,
        'z' => o.null_data = true,
        'Z' => o.null_names = true,
        'a' => o.text = true,
        'I' => o.skip_binary = true,
        'U' => {},
        else => return false,
    }
    return true;
}

fn valuedFlag(sh: *Shell, o: *Options, c: u8, v: Bytes) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    switch (c) {
        'd' => {
            if (std.mem.eql(u8, v, "skip")) o.skip_dirs = true;
            if (std.mem.eql(u8, v, "recurse")) o.recursive = true;
        },
        'e' => {
            try o.patterns.append(a, v);
            assert(o.patterns.items.len > 0);
            o.explicit = true;
        },
        'f' => {
            const data = if (std.mem.eql(u8, v, "-")) sh.takeInput() else sh.readPath(a, v) catch {
                write(sh, 2, try a.print("grep: {s}: No such file or directory\n", .{v}));
                return error.Bad;
            };
            var it = std.mem.splitScalar(u8, data, '\n');
            while (it.next()) |p| {
                if (p.len == 0 and it.peek() == null) break;
                try o.patterns.append(a, p);
            }
            o.explicit = true;
        },
        'm' => o.max = number(sh, v, "max count") orelse return error.Bad,
        'A' => {
            o.after = number(sh, v, "context length") orelse return error.Bad;
            o.context = true;
        },
        'B' => {
            o.before = number(sh, v, "context length") orelse return error.Bad;
            o.context = true;
        },
        'C' => {
            o.after = number(sh, v, "context length") orelse return error.Bad;
            o.before = o.after;
            o.context = true;
        },
        else => unreachable,
    }
    return true;
}

fn parse(sh: *Shell, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var i: u32 = 1;
    var operands = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (operands or arg.len < 2 or arg[0] != '-') {
            try o.files.append(a, arg);
            assert(o.files.items.len > 0);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            operands = true;
            continue;
        }
        const next: ?Bytes = if (i + 1 < argv.len) argv[i + 1] else null;
        if (arg[1] == '-') {
            var used = false;
            const ok = long(sh, o, arg, next, &used) catch return 2;
            if (!ok) {
                write(sh, 2, try a.print("grep: unrecognized option '{s}'\n", .{arg}));
                return usage(sh);
            }
            if (used) i += 1;
            continue;
        }
        if (try shortCluster(sh, o, arg, next)) |used| {
            i += used;
        } else return usage(sh);
    }
    if (!o.explicit) {
        if (o.files.items.len == 0) return usage(sh);
        try o.patterns.append(a, o.files.orderedRemove(0));
    }
    return null;
}

/// Reads one cluster of short options. Returns how many extra arguments it took, or null
/// after an error.
fn shortCluster(sh: *Shell, o: *Options, arg: Bytes, next: ?Bytes) Error!?u32 {
    assert(sh.frames.items.len <= interp.max_frames);
    var k: u32 = 1;
    while (k < arg.len) : (k += 1) {
        const c = arg[k];
        if (std.mem.findScalar(u8, "efmABCd", c) != null) {
            const attached = k + 1 < arg.len;
            const v = if (attached) arg[k + 1 ..] else next orelse {
                const text = "grep: option requires an argument -- '{c}'\n";
                write(sh, 2, try sh.alloc().print(text, .{c}));
                return null;
            };
            _ = valuedFlag(sh, o, c, v) catch return null;
            return if (attached) 0 else 1;
        }
        if (std.ascii.isDigit(c)) {
            var j = k;
            while (j < arg.len and std.ascii.isDigit(arg[j])) j += 1;
            assert(j <= arg.len);
            o.after = std.fmt.parseInt(u32, arg[k..j], 10) catch return null;
            o.before = o.after;
            o.context = true;
            k = j - 1;
            continue;
        }
        if (!flag(o, c)) {
            write(sh, 2, try sh.alloc().print("grep: invalid option -- '{c}'\n", .{c}));
            return null;
        }
    }
    assert(k == arg.len);
    return 0;
}

/// A compiled pattern list: one expression for regular patterns, or the strings of -F.
const Matcher = struct {
    re: ?regex.Regex = null,
    group: u32 = 0,
    fixed: []const Bytes = &.{},
    /// An empty pattern list, which matches no line.
    none: bool = false,
    o: *const Options,
    a: Allocator,

    /// The span of the first match in `line` at or after `from`, or null.
    fn find(m: *const Matcher, line: Bytes, from: u32) Error!?regex.Span {
        assert(line.len <= max_len);
        if (m.none) return null;
        if (m.re) |re| {
            assert(m.fixed.len == 0);
            if (from > line.len) return null;
            assert(from <= line.len);
            const caps = (try regex.searchAt(m.a, re, line, from)) orelse return null;
            return caps[m.group];
        }
        return m.findFixed(line, from);
    }

    fn findFixed(m: *const Matcher, line: Bytes, from: u32) ?regex.Span {
        assert(line.len <= max_len);
        var best: ?regex.Span = null;
        assert(from <= line.len + 1);
        for (m.fixed) |f| {
            var at = from;
            while (at <= line.len) : (at += 1) {
                const hit = if (m.o.fold)
                    std.ascii.findIgnoreCasePos(line, at, f)
                else
                    std.mem.findPos(u8, line, at, f);
                const pos = hit orelse break;
                const span: regex.Span = .{ .start = @intCast(pos), .end = @intCast(pos + f.len) };
                if (m.o.line and (pos != 0 or span.end != line.len)) break;
                if (m.o.word and !wordBounded(line, span)) {
                    at = @intCast(pos);
                    continue;
                }
                if (best == null or span.start < best.?.start or
                    (span.start == best.?.start and span.end > best.?.end)) best = span;
                break;
            }
        }
        return best;
    }
};

fn wordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn wordBounded(line: Bytes, span: regex.Span) bool {
    assert(span.end <= line.len);
    assert(line.len <= max_len);
    const before = span.start > 0 and wordChar(line[span.start - 1]);
    const after = span.end < line.len and wordChar(line[span.end]);
    return !before and !after;
}

fn compile(sh: *Shell, o: *const Options) Error!?Matcher {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var m: Matcher = .{ .o = o, .a = a };
    var pats: std.ArrayList(Bytes) = .empty;
    for (o.patterns.items) |p| {
        var it = std.mem.splitScalar(u8, p, '\n');
        while (it.next()) |piece| try pats.append(a, piece);
    }
    if (pats.items.len == 0) {
        m.none = true;
        return m;
    }
    if (o.syntax == .fixed) {
        m.fixed = pats.items;
        return m;
    }
    var src: std.ArrayList(u8) = .empty;
    for (pats.items, 0..) |p, k| {
        if (k > 0) try src.append(a, '|');
        const ere = switch (o.syntax) {
            .basic => try regex.fromBasic(a, p),
            .perl => try @import("rg.zig").perlToEre(a, p) orelse p,
            else => p,
        };
        try src.print(a, "({s})", .{ere});
    }
    const body = src.items;
    const wrapped = if (o.line)
        try a.print("^({s})$", .{body})
    else if (o.word)
        try a.print("\\b({s})\\b", .{body})
    else
        body;
    m.group = if (o.line or o.word) 1 else 0;
    m.re = regex.compile(a, wrapped, o.fold) catch {
        write(sh, 2, "grep: Unmatched ( or \\(\n");
        return null;
    };
    return m;
}

/// The state of one search over one input.
const Run = struct {
    sh: *Shell,
    o: *const Options,
    m: *const Matcher,
    out: std.ArrayList(u8) = .empty,
    /// Whether an earlier input printed a line, so the next group needs a separator.
    printed: bool = false,
};

fn selects(r: *Run, line: Bytes) Error!bool {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    const hit = (try r.m.find(line, 0)) != null;
    return hit != r.o.invert;
}

fn prefix(r: *Run, name: ?Bytes, n: u32, offset: u32, sep: u8) Error!void {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    const a = r.sh.alloc();
    if (name) |f| try r.out.print(a, "{s}{c}", .{ f, if (r.o.null_names) 0 else sep });
    if (r.o.number) try r.out.print(a, "{d}{c}", .{ n, sep });
    if (r.o.byte_offset) try r.out.print(a, "{d}{c}", .{ offset, sep });
}

fn printOnly(r: *Run, line: Bytes, name: ?Bytes, n: u32, offset: u32) Error!void {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    const a = r.sh.alloc();
    var from: u32 = 0;
    while (from <= line.len) {
        const span = (try r.m.find(line, from)) orelse break;
        assert(span.start <= span.end);
        assert(span.end <= line.len);
        if (span.end == span.start) {
            from = span.end + 1;
            continue;
        }
        try prefix(r, name, n, offset + span.start, ':');
        try r.out.appendSlice(a, line[span.start..span.end]);
        try r.out.append(a, if (r.o.null_data) 0 else '\n');
        from = span.end;
    }
}

/// Searches one input. Returns the number of selected lines.
fn search(r: *Run, data: Bytes, name: ?Bytes) Error!u64 {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    const a = r.sh.alloc();
    const o = r.o;
    const delim: u8 = if (o.null_data) 0 else '\n';
    const ends = data.len > 0 and data[data.len - 1] == delim;
    const body = if (ends) data[0 .. data.len - 1] else data;
    var lines: std.ArrayList(Bytes) = .empty;
    if (data.len > 0) {
        var it = std.mem.splitScalar(u8, body, delim);
        while (it.next()) |l| try lines.append(a, l);
    }
    var count: u64 = 0;
    var last_printed: ?u32 = null;
    var after_left: u32 = 0;
    var offset: u32 = 0;
    const quiet = o.quiet or o.count or o.list != 0;
    for (lines.items, 0..) |line, index| {
        const k: u32 = @intCast(index);
        defer offset += @intCast(line.len + 1);
        if (o.max) |max| if (count >= max) {
            if (after_left > 0 and !quiet and !(try selects(r, line))) {
                try contextLine(r, line, name, k, offset, &last_printed);
                after_left -= 1;
                continue;
            }
            break;
        };
        if (!try selects(r, line)) {
            if (after_left > 0 and !quiet) {
                try contextLine(r, line, name, k, offset, &last_printed);
                after_left -= 1;
            }
            continue;
        }
        count += 1;
        if (quiet) continue;
        try leading(r, lines.items, name, k, &last_printed);
        if (o.only and !o.invert) {
            try printOnly(r, line, name, k + 1, offset);
        } else {
            try prefix(r, name, k + 1, offset, ':');
            try r.out.appendSlice(a, line);
            assert(r.out.items.len >= line.len);
            try r.out.append(a, delim);
        }
        last_printed = k;
        after_left = o.after;
    }
    if (last_printed != null) r.printed = true;
    return count;
}

fn separator(r: *Run, k: u32, last: ?u32) Error!void {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    if (!r.o.context) return;
    const sep = r.o.group_separator orelse return;
    const gap = if (last) |l| k > l + 1 else r.printed;
    if (gap) try r.out.print(r.sh.alloc(), "{s}\n", .{sep});
}

fn contextLine(
    r: *Run,
    line: Bytes,
    name: ?Bytes,
    k: u32,
    offset: u32,
    last: *?u32,
) Error!void {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    try separator(r, k, last.*);
    try prefix(r, name, k + 1, offset, '-');
    try r.out.appendSlice(r.sh.alloc(), line);
    try r.out.append(r.sh.alloc(), '\n');
    last.* = k;
}

fn leading(r: *Run, lines: []const Bytes, name: ?Bytes, k: u32, last: *?u32) Error!void {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    const from = if (k >= r.o.before) k - r.o.before else 0;
    const start = if (last.*) |l| @max(from, l + 1) else from;
    assert(from <= k);
    try separator(r, if (start < k) start else k, last.*);
    var offset: u32 = 0;
    for (lines[0..start]) |l| offset += @intCast(l.len + 1);
    var j = start;
    while (j < k) : (j += 1) {
        try prefix(r, name, j + 1, offset, '-');
        try r.out.appendSlice(r.sh.alloc(), lines[j]);
        try r.out.append(r.sh.alloc(), '\n');
        offset += @intCast(lines[j].len + 1);
        last.* = j;
    }
}

/// The files a recursive search reads under a path, in name order.
fn walk(sh: *Shell, o: *const Options, root: Bytes, out: *std.ArrayList(Bytes)) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var todo: std.ArrayList(Bytes) = .empty;
    try todo.append(a, root);
    assert(todo.items.len > 0);
    for (0..1 << 16) |_| {
        const dir = todo.pop() orelse return;
        const names = try sh.listDir(a, dir);
        var k = names.len;
        var subdirs: std.ArrayList(Bytes) = .empty;
        var found: std.ArrayList(Bytes) = .empty;
        while (k > 0) {
            k -= 1;
            const path = if (std.mem.eql(u8, dir, ".") and !std.mem.eql(u8, root, "."))
                names[k]
            else
                try a.print("{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), names[k] });
            if (sh.isDir(a, path)) {
                if (!try skippedDir(sh, o, names[k])) try subdirs.append(a, path);
            } else if (try wanted(sh, o, names[k])) try found.append(a, path);
        }
        std.mem.reverse(Bytes, found.items);
        try out.appendSlice(a, found.items);
        try todo.appendSlice(a, subdirs.items);
    }
    return error.Limit;
}

/// Reports whether --include and --exclude keep a file. The last glob that matches decides,
/// and a file none matches is kept unless the first glob is an include, as GNU grep 3.11's
/// `excluded_file_name` decides.
fn wanted(sh: *Shell, o: *const Options, name: Bytes) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    const filters = o.filters.items;
    if (filters.len == 0) return true;
    var keep = !filters[0].include;
    for (filters) |f| {
        const pattern = try glob.compile(a, f.glob, null, false);
        if (try glob.matches(a, pattern, name, false)) keep = f.include;
    }
    return keep;
}

fn skippedDir(sh: *Shell, o: *const Options, name: Bytes) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    for (o.exclude_dir.items) |p| {
        if (try glob.matches(a, try glob.compile(a, p, null, false), name, false)) return true;
    }
    return false;
}

/// The `grep` tool.
pub fn grep(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    var o: Options = .{};
    // GNU grep 3.11 still installs egrep and fgrep as `grep -E` and `grep -F`.
    if (std.mem.eql(u8, argv[0], "egrep")) o.syntax = .extended;
    if (std.mem.eql(u8, argv[0], "fgrep")) o.syntax = .fixed;
    if (try parse(sh, argv, &o)) |status| return status;
    const m = (try compile(sh, &o)) orelse return 2;
    var r: Run = .{ .sh = sh, .o = &o, .m = &m };
    const a = sh.alloc();
    var inputs: std.ArrayList(Bytes) = .empty;
    var dirs = o.files.items.len == 0 and o.recursive;
    if (o.files.items.len == 0 and !o.recursive) try inputs.append(a, "-");
    if (dirs) {
        try walk(sh, &o, ".", &inputs);
        // GNU grep names files under the implicit operand without a leading `./`.
        for (inputs.items) |*f| if (std.mem.startsWith(u8, f.*, "./")) {
            f.* = f.*[2..];
        };
    }
    for (o.files.items) |f| {
        if (o.recursive and sh.isDir(a, f)) {
            dirs = true;
            try walk(sh, &o, f, &inputs);
        } else if (try wanted(sh, &o, f)) try inputs.append(a, f);
    }
    const many = inputs.items.len > 1 or dirs or o.files.items.len > 1;
    var status: u8 = 1;
    var failed = false;
    for (inputs.items) |f| {
        const stdin = std.mem.eql(u8, f, "-");
        const label = if (stdin) o.label else f;
        if (!stdin and sh.isDir(a, f)) {
            if (o.skip_dirs) continue;
            if (!o.silent) write(sh, 2, try a.print("grep: {s}: Is a directory\n", .{f}));
            failed = true;
            continue;
        }
        const data = if (stdin) sh.takeInput() else sh.readPath(a, f) catch {
            const text = "grep: {s}: No such file or directory\n";
            if (!o.silent) write(sh, 2, try a.print(text, .{f}));
            failed = true;
            continue;
        };
        const show = o.names orelse many;
        const binary = !o.text and !o.null_data and std.mem.findScalar(u8, data, 0) != null;
        if (binary and o.skip_binary) continue;
        const mark = r.out.items.len;
        const count = try search(&r, data, if (show) label else null);
        const lines = !(o.count or o.quiet or o.list != 0);
        if (binary and lines and count > 0) {
            // GNU grep 3.11 reports a match in a binary file instead of its lines.
            r.out.shrinkRetainingCapacity(mark);
            try sh.write(1, r.out.items);
            r.out.clearRetainingCapacity();
            assert(r.out.items.len == 0);
            write(sh, 2, try a.print("grep: {s}: binary file matches\n", .{label}));
        }
        if (count > 0) status = 0;
        try report(&r, label, show, count);
        if (o.quiet and count > 0) break;
    }
    try sh.write(1, r.out.items);
    if (failed and !(o.quiet and status == 0)) return 2;
    return status;
}

fn report(r: *Run, label: Bytes, show: bool, count: u64) Error!void {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    const a = r.sh.alloc();
    if (r.o.quiet) return;
    const end: u8 = if (r.o.null_names) 0 else '\n';
    if (r.o.list == 'l' and count > 0) {
        try r.out.print(a, "{s}{c}", .{ label, end });
    } else if (r.o.list == 'L' and count == 0) {
        try r.out.print(a, "{s}{c}", .{ label, end });
    } else if (r.o.count and r.o.list == 0) {
        if (show) try r.out.print(a, "{s}{c}", .{ label, @as(u8, if (r.o.null_names) 0 else ':') });
        try r.out.print(a, "{d}\n", .{count});
    }
}
