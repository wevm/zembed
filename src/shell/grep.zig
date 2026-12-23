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
const scan = @import("scan.zig");
const jobs = @import("jobs.zig");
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
    /// `-R` follows every symbolic link, where `-r` follows only those on the command line.
    deref: bool = false,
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
    /// Whether `--color=always` came, so output carries GREP_COLORS escapes.
    color: bool = false,
};

/// The SGR codes GNU grep 3.11 reads from GREP_COLORS, with its defaults. `ne` drops the
/// erase-to-end-of-line after each code.
const Colors = struct {
    ms: Bytes = "01;31",
    mc: Bytes = "01;31",
    sl: Bytes = "",
    cx: Bytes = "",
    file: Bytes = "35",
    ln: Bytes = "32",
    bn: Bytes = "32",
    se: Bytes = "36",
    ne: bool = false,
};

/// Reads GREP_COLORS: `name=code` items and the `ne` flag, separated by colons.
fn parseColors(text: Bytes) Colors {
    assert(text.len <= max_len);
    var c: Colors = .{};
    var it = std.mem.splitScalar(u8, text, ':');
    for (0..text.len + 1) |_| {
        const item = it.next() orelse break;
        if (std.mem.eql(u8, item, "ne")) c.ne = true;
        const eq = std.mem.findScalar(u8, item, '=') orelse continue;
        const key = item[0..eq];
        const code = item[eq + 1 ..];
        if (std.mem.eql(u8, key, "mt")) {
            c.ms = code;
            c.mc = code;
        }
        const fields = .{ "ms", "mc", "sl", "cx", "ln", "bn", "se" };
        inline for (fields) |f| if (std.mem.eql(u8, key, f)) {
            @field(c, f) = code;
        };
        if (std.mem.eql(u8, key, "fn")) c.file = code;
    }
    assert(c.se.len <= max_len);
    return c;
}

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
    if (std.mem.eql(u8, name, "color") or std.mem.eql(u8, name, "colour")) {
        // Only `always` colors: `auto` finds no terminal, as on a pipe.
        o.color = eq != null and std.mem.eql(u8, arg[eq.? + 1 ..], "always");
        return true;
    }
    const ignored = [_]Bytes{ "line-buffered", "binary-files" };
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
        'r', 'R' => {
            o.recursive = true;
            o.deref = o.deref or c == 'R';
        },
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
            if (used == std.math.maxInt(u32)) return 2;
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
            // A bad value fails without the usage text.
            _ = valuedFlag(sh, o, c, v) catch return std.math.maxInt(u32);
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

    /// Whether a match exists in `line` at or after `from`.
    fn has(m: *const Matcher, line: Bytes, from: u32) Error!bool {
        assert(line.len <= max_len);
        if (m.none) return false;
        if (m.re) |re| return from <= line.len and try regex.matches(m.a, re, line, from);
        return m.findFixed(line, from) != null;
    }

    fn findFixed(m: *const Matcher, line: Bytes, from: u32) ?regex.Span {
        assert(line.len <= max_len);
        var best: ?regex.Span = null;
        assert(from <= line.len + 1);
        for (m.fixed) |f| {
            var at = from;
            while (at <= line.len) : (at += 1) {
                const hit: ?u32 = if (f.len == 0)
                    @intCast(at)
                else if (m.o.fold)
                    scan.findFold(line, at, f)
                else
                    scan.find(line, at, f);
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
    // A single pattern without metacharacters matches as the string it spells, in every
    // syntax, so it skips the regular expression machine.
    const plain = pats.items.len == 1 and !o.word and !o.line and
        std.mem.findAny(u8, pats.items[0], "\\.[]*^$+?(){}|") == null;
    if (o.syntax == .fixed or plain) {
        m.fixed = pats.items;
        return m;
    }
    var src: std.ArrayList(u8) = .empty;
    // Each pattern sits in a group of its own, after the `-x` or `-w` group.
    var groups: u32 = @intFromBool(o.line or o.word);
    for (pats.items, 0..) |raw, k| {
        if (patternError(o.syntax, raw)) |text| {
            write(sh, 2, try a.print("grep: {s}\n", .{text}));
            return null;
        }
        var p = raw;
        if (o.syntax == .extended and p.len > 0 and std.mem.findScalar(u8, "*+?", p[0]) != null) {
            // GNU grep warns and drops a repetition with nothing to repeat.
            write(sh, 2, try a.print("grep: warning: {c} at start of expression\n", .{p[0]}));
            p = p[1..];
        }
        if (k > 0) try src.append(a, '|');
        const ere = switch (o.syntax) {
            .basic => try regex.fromBasic(a, p),
            .perl => try @import("rg.zig").perlToEre(a, p) orelse p,
            else => p,
        };
        groups += 1;
        const shifted = try shiftRefs(a, ere, groups) orelse {
            write(sh, 2, "grep: Invalid back reference\n");
            return null;
        };
        groups += shifted.groups;
        try src.print(a, "({s})", .{shifted.text});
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

const Shifted = struct { text: Bytes, groups: u32 };

/// Moves each back-reference of an extended expression past the `offset` groups before it,
/// and counts the expression's own groups. Returns null for a reference past `\9`.
fn shiftRefs(a: Allocator, ere: Bytes, offset: u32) Error!?Shifted {
    assert(ere.len <= max_len);
    assert(offset > 0);
    var out: std.ArrayList(u8) = .empty;
    var groups: u32 = 0;
    var bracket = false;
    var i: u32 = 0;
    while (i < ere.len) : (i += 1) {
        const c = ere[i];
        if (bracket) {
            if (c == ']') bracket = false;
            try out.append(a, c);
            continue;
        }
        if (c == '\\' and i + 1 < ere.len) {
            const n = ere[i + 1];
            i += 1;
            if (n < '1' or n > '9') {
                try out.appendSlice(a, &.{ c, n });
                continue;
            }
            const ref = n - '0' + offset;
            if (n - '0' > groups or ref > 9) return null;
            try out.appendSlice(a, &.{ '\\', @intCast('0' + ref) });
            continue;
        }
        if (c == '[') {
            bracket = true;
            // A `]` first in the set is a member, not its end.
            if (i + 1 < ere.len and ere[i + 1] == '^') {
                try out.append(a, c);
                i += 1;
            }
            try out.append(a, ere[i]);
            if (i + 1 < ere.len and ere[i + 1] == ']') {
                try out.append(a, ']');
                i += 1;
            }
            continue;
        }
        if (c == '(') groups += 1;
        try out.append(a, c);
    }
    assert(out.items.len >= ere.len);
    return .{ .text = out.items, .groups = groups };
}

/// The error GNU grep 3.11 reports for a malformed pattern, or null. It checks groups,
/// a BRE interval and bracket expressions such as `[:space:]` written without the outer
/// brackets.
fn patternError(syntax: Syntax, p: Bytes) ?Bytes {
    assert(p.len <= max_len);
    if (syntax == .fixed or syntax == .perl) return null;
    assert(syntax == .basic or syntax == .extended);
    const basic = syntax == .basic;
    var groups: u32 = 0;
    var i: u32 = 0;
    while (i < p.len) {
        const c = p[i];
        const n: u8 = if (i + 1 < p.len) p[i + 1] else 0;
        if (c == '\\' and basic and n == '{') {
            const close = std.mem.findPos(u8, p, i + 2, "\\}") orelse return "Unmatched \\{";
            i = @intCast(close + 2);
            continue;
        }
        const opens = if (basic) c == '\\' and n == '(' else c == '(';
        const closes = if (basic) c == '\\' and n == ')' else c == ')';
        if (opens) groups += 1;
        if (closes and groups > 0) groups -= 1;
        if (c == '[') {
            const end = bracketEnd(p, i) orelse return "Unmatched [, [^, [:, [., or [=";
            const inner = p[i + 1 .. end - 1];
            const class = inner.len >= 2 and inner[0] == ':' and inner[inner.len - 1] == ':';
            if (class) return "character class syntax is [[:space:]], not [:space:]";
            i = end;
            continue;
        }
        i += if (c == '\\') 2 else 1;
    }
    if (groups > 0) return "Unmatched ( or \\(";
    return null;
}

/// Returns the index past the `]` that closes the bracket expression at `open`, or null.
fn bracketEnd(p: Bytes, open: u32) ?u32 {
    assert(open < p.len);
    assert(p[open] == '[');
    var j = open + 1;
    if (j < p.len and p[j] == '^') j += 1;
    if (j < p.len and p[j] == ']') j += 1;
    while (j < p.len) {
        if (p[j] == ']') return j + 1;
        if (p[j] == '[' and j + 1 < p.len and std.mem.findScalar(u8, ":=.", p[j + 1]) != null) {
            const close = [_]u8{ p[j + 1], ']' };
            const end = std.mem.findPos(u8, p, j + 2, &close) orelse return null;
            j = @intCast(end + 2);
            continue;
        }
        j += 1;
    }
    return null;
}

/// The state of one search over one input.
const Run = struct {
    sh: *Shell,
    o: *const Options,
    m: *const Matcher,
    out: std.ArrayList(u8) = .empty,
    /// Whether an earlier input printed a line, so the next group needs a separator.
    printed: bool = false,
    colors: ?Colors = null,
    /// The lines of earlier chunks of a streamed input, which line numbers count from.
    line_base: u64 = 0,
};

/// Starts an SGR code, as GNU grep's pr_sgr_start does: nothing for an empty code.
fn sgrStart(r: *Run, code: Bytes) Error!void {
    assert(r.out.items.len <= max_len);
    const c = r.colors orelse return;
    if (code.len == 0) return;
    try r.out.print(r.sh.alloc(), "\x1b[{s}m{s}", .{ code, if (c.ne) "" else "\x1b[K" });
}

fn sgrEnd(r: *Run, code: Bytes) Error!void {
    assert(r.out.items.len <= max_len);
    const c = r.colors orelse return;
    if (code.len == 0) return;
    try r.out.appendSlice(r.sh.alloc(), if (c.ne) "\x1b[m" else "\x1b[m\x1b[K");
}

/// Appends `text` in the color `code` names.
fn paint(r: *Run, code: Bytes, text: Bytes) Error!void {
    assert(r.out.items.len <= max_len);
    assert(text.len <= max_len);
    try sgrStart(r, code);
    try r.out.appendSlice(r.sh.alloc(), text);
    try sgrEnd(r, code);
}

/// Appends a line's text. With color, each match takes the match color and the text around
/// it the line color, as GNU grep's print_line_middle and print_line_tail do.
fn lineText(r: *Run, line: Bytes, selected: bool) Error!void {
    assert(r.out.items.len <= max_len);
    assert(line.len <= max_len);
    const a = r.sh.alloc();
    const c = r.colors orelse return r.out.appendSlice(a, line);
    const lc = if (selected) c.sl else c.cx;
    const mc = if (selected) c.ms else c.mc;
    var cur: u32 = 0;
    var from: u32 = 0;
    while (from <= line.len) {
        const span = (try r.m.find(line, from)) orelse break;
        if (span.end == span.start) {
            from = span.end + 1;
            continue;
        }
        try sgrStart(r, lc);
        try r.out.appendSlice(a, line[cur..span.start]);
        try paint(r, mc, line[span.start..span.end]);
        cur = span.end;
        from = span.end;
    }
    if (cur < line.len) try paint(r, lc, line[cur..]);
}

fn colorOf(r: *Run, comptime field: []const u8) Bytes {
    assert(r.out.items.len <= max_len);
    const c = r.colors orelse return "";
    return @field(c, field);
}

fn selects(r: *Run, line: Bytes) Error!bool {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    return (try r.m.has(line, 0)) != r.o.invert;
}

fn prefix(r: *Run, name: ?Bytes, n: u32, offset: u32, sep: u8) Error!void {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    const a = r.sh.alloc();
    const se = colorOf(r, "se");
    if (name) |f| {
        try paint(r, colorOf(r, "file"), f);
        if (r.o.null_names) try r.out.append(a, 0) else try paint(r, se, &.{sep});
    }
    if (r.o.number) {
        try paint(r, colorOf(r, "ln"), try a.print("{d}", .{n + r.line_base}));
        try paint(r, se, &.{sep});
    }
    if (r.o.byte_offset) {
        try paint(r, colorOf(r, "bn"), try a.print("{d}", .{offset}));
        try paint(r, se, &.{sep});
    }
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
        try paint(r, colorOf(r, "ms"), line[span.start..span.end]);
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
    if (anchor(r)) |at| {
        var st: Scan = .{};
        if (data.len > 0) try scanLines(r, body, name, at, &st);
        return st.count;
    }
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
        try leading(r, lines.items, name, k, offset, &last_printed);
        if (o.only and !o.invert) {
            try printOnly(r, line, name, k + 1, offset);
        } else {
            try prefix(r, name, k + 1, offset, ':');
            try lineText(r, line, true);
            try r.out.append(a, delim);
        }
        last_printed = k;
        after_left = o.after;
    }
    if (last_printed != null) r.printed = true;
    return count;
}

/// The text every selected line contains, and whether every match starts with it.
const Anchor = struct { text: Bytes, starts: bool };

/// The anchor of a search over the whole input, when one can find the selected lines: no
/// context, and no case folding of a regex. An inverted match takes it without `-o`, `-m`
/// or colors, so the lines between two anchors print as they are.
fn anchor(r: *Run) ?Anchor {
    const o = r.o;
    const m = r.m;
    assert(o.before <= max_len);
    // A context option prints group separators even at zero lines, as `-A0` does.
    if (o.context or o.before != 0 or o.after != 0 or m.none) return null;
    if (o.invert and (o.only or o.max != null or r.colors != null)) return null;
    if (o.fold and m.re != null) return null;
    const found: Anchor = blk: {
        if (m.re) |re| {
            // A prefix half as long as the longest required text filters about as well.
            const starts = re.prefix.len > 0 and re.prefix.len * 2 >= re.required.len;
            break :blk .{ .text = if (starts) re.prefix else re.required, .starts = starts };
        }
        break :blk .{ .text = if (m.fixed.len == 1) m.fixed[0] else "", .starts = true };
    };
    if (found.text.len == 0) return null;
    const delim: u8 = if (o.null_data) 0 else '\n';
    if (std.mem.findScalar(u8, found.text, delim) != null) return null;
    return found;
}

/// Where a search over successive runs of lines stands.
const Scan = struct {
    count: u64 = 0,
    /// The lines before the current run, counted only for `-n`.
    lines: u32 = 0,
    /// The byte offset of the current run in its input.
    base: u32 = 0,
    binary: bool = false,
};

/// Selects lines as `search` does in `body`, a run of whole lines without its last
/// delimiter, by finding `anchor` at vector speed and checking only the lines it lands in.
fn scanLines(r: *Run, body: Bytes, name: ?Bytes, at: Anchor, st: *Scan) Error!void {
    assert(body.len <= max_len);
    const o = r.o;
    const text = at.text;
    const exact = r.m.re == null and !o.word and !o.line;
    const delim: u8 = if (o.null_data) 0 else '\n';
    const quiet = o.quiet or o.count or o.list != 0;
    const a = r.sh.alloc();
    var k = st.lines;
    var counted: u32 = 0;
    var pos: u32 = 0;
    while (pos <= body.len) {
        if (o.max) |max| if (st.count >= max) break;
        const found = if (o.fold) scan.findFold(body, pos, text) else scan.find(body, pos, text);
        const hit = found orelse {
            // No line past `pos` holds the anchor, so `-v` selects them all.
            const rest: Lines = .{ .from = pos, .to = @intCast(body.len) };
            if (o.invert) try invertSpan(r, body, rest, name, st, &k, &counted);
            break;
        };
        const start = scan.after(body, pos, hit, delim);
        const end: u32 = @intCast(std.mem.findScalarPos(u8, body, hit, delim) orelse body.len);
        assert(start <= hit);
        if (o.invert and start > pos) {
            try invertSpan(r, body, .{ .from = pos, .to = start - 1 }, name, st, &k, &counted);
        }
        pos = end + 1;
        const line = body[start..end];
        // No match starts before the first occurrence of a text that every match starts with.
        const from = if (at.starts) hit - start else 0;
        const matched = exact or try r.m.has(line, from);
        if (matched == o.invert) continue;
        st.count += 1;
        if (quiet) continue;
        if (o.number) k += scan.count(body[counted..start], delim);
        counted = start;
        if (o.only) {
            try printOnly(r, line, name, k + 1, st.base + start);
        } else {
            try prefix(r, name, k + 1, st.base + start, ':');
            try lineText(r, line, true);
            try r.out.append(a, delim);
        }
        r.printed = true;
    }
    if (o.number) st.lines = k + scan.count(body[counted..], delim) + 1;
    st.base += @intCast(body.len + 1);
}

/// A run of whole lines in a buffer: from `from` to the delimiter or end at `to`.
const Lines = struct { from: u32, to: u32 };

/// The lines of `body` from `span.from` to the delimiter at `span.to`, none of which holds
/// the anchor, so `-v` selects every one. Without a prefix they print as one copy.
fn invertSpan(
    r: *Run,
    body: Bytes,
    span: Lines,
    name: ?Bytes,
    st: *Scan,
    k: *u32,
    counted: *u32,
) Error!void {
    assert(span.from <= span.to);
    assert(span.to <= body.len);
    const o = r.o;
    const a = r.sh.alloc();
    const delim: u8 = if (o.null_data) 0 else '\n';
    const lines = body[span.from..span.to];
    st.count += scan.count(lines, delim) + 1;
    if (o.quiet or o.count or o.list != 0) return;
    r.printed = true;
    if (name == null and !o.number and !o.byte_offset) {
        try r.out.ensureUnusedCapacity(a, lines.len + 1);
        r.out.appendSliceAssumeCapacity(lines);
        r.out.appendAssumeCapacity(delim);
        return;
    }
    var at = span.from;
    for (0..lines.len + 1) |_| {
        const found = std.mem.findScalarPos(u8, body[0..span.to], at, delim);
        const end: u32 = @intCast(found orelse span.to);
        if (o.number) k.* += scan.count(body[counted.*..at], delim);
        counted.* = at;
        try prefix(r, name, k.* + 1, st.base + at, ':');
        try r.out.appendSlice(a, body[at..end]);
        try r.out.append(a, delim);
        if (end >= span.to) break;
        at = end + 1;
    }
}

/// The bytes a chunked search asks the volume for at once, which stay in cache between
/// requests instead of faulting in a copy of the whole file.
const chunk_bytes = 128 << 10;

/// Searches the volume file `full` in chunks as `scanLines` searches one buffer. A line
/// that spans two chunks moves to a buffer of its own.
fn searchChunks(r: *Run, full: Bytes, name: ?Bytes, at: Anchor) Error!Scan {
    assert(full.len > 0);
    const o = r.o;
    const delim: u8 = if (o.null_data) 0 else '\n';
    const binary_check = !o.text and !o.null_data;
    const settled = (o.quiet or o.list != 0) and !o.count;
    var st: Scan = .{};
    var carry: std.ArrayList(u8) = .empty;
    var offset: u32 = 0;
    for (0..max_len / chunk_bytes + 1) |_| {
        const data = try r.sh.readRange(full, offset, chunk_bytes);
        offset += @intCast(data.len);
        if (binary_check and !st.binary) st.binary = std.mem.findScalar(u8, data, 0) != null;
        if (st.binary and o.skip_binary) return st;
        var rest = data;
        if (carry.items.len > 0) {
            const head = std.mem.findScalar(u8, rest, delim) orelse rest.len;
            try carry.appendSlice(r.sh.alloc(), rest[0..head]);
            if (head < rest.len) {
                try scanLines(r, carry.items, name, at, &st);
                carry.clearRetainingCapacity();
                rest = rest[head + 1 ..];
            } else rest = "";
        }
        const cut = scan.after(rest, 0, @intCast(rest.len), delim);
        if (cut > 0) try scanLines(r, rest[0 .. cut - 1], name, at, &st);
        try carry.appendSlice(r.sh.alloc(), rest[cut..]);
        const done = if (o.max) |max| st.count >= max else false;
        if (done or (settled and st.count > 0)) return st;
        if (data.len < chunk_bytes) break;
    }
    if (carry.items.len > 0) try scanLines(r, carry.items, name, at, &st);
    return st;
}

fn separator(r: *Run, k: u32, last: ?u32) Error!void {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    if (!r.o.context) return;
    const sep = r.o.group_separator orelse return;
    const gap = if (last) |l| k > l + 1 else r.printed;
    if (!gap) return;
    try paint(r, colorOf(r, "se"), sep);
    try r.out.append(r.sh.alloc(), '\n');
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
    try lineText(r, line, false);
    try r.out.append(r.sh.alloc(), '\n');
    last.* = k;
}

/// Prints the context lines before line `k`, which starts at byte `at`.
fn leading(r: *Run, lines: []const Bytes, name: ?Bytes, k: u32, at: u32, last: *?u32) Error!void {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    const from = if (k >= r.o.before) k - r.o.before else 0;
    const start = if (last.*) |l| @max(from, l + 1) else from;
    assert(from <= k);
    try separator(r, if (start < k) start else k, last.*);
    // Only the few context lines before `k` count back from its offset.
    var offset = at;
    for (lines[start..k]) |l| offset -= @intCast(l.len + 1);
    var j = start;
    while (j < k) : (j += 1) {
        try prefix(r, name, j + 1, offset, '-');
        try lineText(r, lines[j], false);
        try r.out.append(r.sh.alloc(), '\n');
        offset += @intCast(lines[j].len + 1);
        last.* = j;
    }
}

/// The inputs of a search, and for each whether a walk found it a regular file, which needs
/// no further stat.
const Inputs = struct {
    paths: std.ArrayList(Bytes) = .empty,
    regular: std.ArrayList(bool) = .empty,

    fn append(in: *Inputs, a: std.mem.Allocator, path: Bytes, regular: bool) Error!void {
        assert(in.paths.items.len == in.regular.items.len);
        try in.paths.append(a, path);
        try in.regular.append(a, regular);
        assert(in.paths.items.len == in.regular.items.len);
    }
};

const Found = struct { path: Bytes, regular: bool };

/// The files a recursive search reads under a path, in name order.
fn walk(sh: *Shell, o: *const Options, root: Bytes, out: *Inputs) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var todo: std.ArrayList(Bytes) = .empty;
    try todo.append(a, root);
    assert(todo.items.len > 0);
    for (0..1 << 16) |_| {
        const dir = todo.pop() orelse return;
        const names = try sh.listKinds(a, dir);
        var k = names.len;
        var subdirs: std.ArrayList(Bytes) = .empty;
        var found: std.ArrayList(Found) = .empty;
        while (k > 0) {
            k -= 1;
            const name = names[k].name;
            const path = if (std.mem.eql(u8, dir, ".") and !std.mem.eql(u8, root, "."))
                name
            else
                try a.print("{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), name });
            // The listing's kind answers as a directory entry's type does, and only a link
            // that -R follows needs a stat.
            const kind = names[k].kind;
            if (kind == 'l' and !o.deref) continue;
            const st = if (kind == 'l') sh.stat(a, path) else null;
            const is_dir = if (kind == 'l') (if (st) |r| r.whole else false) else kind == 'd';
            if (is_dir) {
                if (!try skippedDir(sh, o, name)) try subdirs.append(a, path);
            } else if (try wanted(sh, o, name)) {
                try found.append(a, .{ .path = path, .regular = kind == 'f' });
            }
        }
        std.mem.reverse(Found, found.items);
        for (found.items) |item| try out.append(a, item.path, item.regular);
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

/// Whether no line can match, as with `-f /dev/null` or `-m 0`, where GNU grep 3.11 fails
/// at once unless -L lists the files.
fn hopeless(o: *const Options, m: *const Matcher) bool {
    assert(o.patterns.items.len <= max_len);
    assert(m.none or o.patterns.items.len > 0);
    if (o.list == 'L') return false;
    return o.max == 0 or (m.none and !o.invert and !o.line and !o.word);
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
    if (hopeless(&o, &m)) return 1;
    var r: Run = .{ .sh = sh, .o = &o, .m = &m };
    if (o.color) r.colors = parseColors(sh.scalar("GREP_COLORS") orelse "");
    const a = sh.alloc();
    var inputs: Inputs = .{};
    var dirs = o.files.items.len == 0 and o.recursive;
    if (o.files.items.len == 0 and !o.recursive) try inputs.append(a, "-", false);
    if (dirs) {
        try walk(sh, &o, ".", &inputs);
        // GNU grep names files under the implicit operand without a leading `./`.
        for (inputs.paths.items) |*f| if (std.mem.startsWith(u8, f.*, "./")) {
            f.* = f.*[2..];
        };
    }
    for (o.files.items) |f| {
        if (o.recursive and sh.isDir(a, f)) {
            dirs = true;
            try walk(sh, &o, f, &inputs);
        } else if (try wanted(sh, &o, f)) try inputs.append(a, f, false);
    }
    const many = inputs.paths.items.len > 1 or dirs or o.files.items.len > 1;
    if (try onPipe(&r, argv, inputs.paths.items, many)) |status| return status;
    var status: u8 = 1;
    var failed = false;
    for (inputs.paths.items, inputs.regular.items) |f, regular| {
        const stdin = std.mem.eql(u8, f, "-");
        const label = if (stdin) o.label else f;
        if (!stdin and !regular and sh.isDir(a, f)) {
            if (o.skip_dirs) continue;
            if (!o.silent) write(sh, 2, try a.print("grep: {s}: Is a directory\n", .{f}));
            failed = true;
            continue;
        }
        const show = o.names orelse many;
        const mark = r.out.items.len;
        const at = anchor(&r);
        const full = if (stdin or at == null)
            null
        else if (regular) sh.volumePath(a, f) else sh.volumeFile(a, f);
        if (full) |path| {
            const st = try searchChunks(&r, path, if (show) label else null, at.?);
            if (st.binary and o.skip_binary) {
                r.out.shrinkRetainingCapacity(mark);
                continue;
            }
            if (try settle(&r, label, show, st.count, st.binary, mark)) status = 0;
            if (o.quiet and st.count > 0) break;
            continue;
        }
        // Nothing below asks the volume for more until the next input.
        const data = if (stdin) sh.takeInput() else sh.viewPath(a, f) catch {
            const text = "grep: {s}: No such file or directory\n";
            if (!o.silent) write(sh, 2, try a.print(text, .{f}));
            failed = true;
            continue;
        };
        const binary = !o.text and !o.null_data and std.mem.findScalar(u8, data, 0) != null;
        if (binary and o.skip_binary) continue;
        const count = try search(&r, data, if (show) label else null);
        if (try settle(&r, label, show, count, binary, mark)) status = 0;
        if (o.quiet and count > 0) break;
    }
    try sh.write(1, r.out.items);
    if (failed and !(o.quiet and status == 0)) return 2;
    return status;
}

/// Reads standard input on a pipeline's pipe that a process still writes: standard input
/// alone without context, offsets or NUL lines streams, and other inputs wait for the end.
/// Returns null once the input ended, for the search of whole inputs.
fn onPipe(r: *Run, argv: []const Bytes, inputs: []const Bytes, many: bool) Error!?u8 {
    assert(argv.len > 0);
    const sh = r.sh;
    const o = r.o;
    const resumed = sh.unpark(grep);
    const alone = inputs.len == 1 and std.mem.eql(u8, inputs[0], "-") and !o.recursive;
    const plain = o.before == 0 and o.after == 0 and !o.byte_offset and !o.null_data;
    if (alone and plain and (resumed != null or !jobs.inputEnded(sh))) {
        return try stream(r, argv, o.names orelse many, resumed);
    }
    if (!jobs.namesStdin(inputs) or !jobs.readWaits(sh, .end)) return null;
    sh.parking = .{ .tool = grep, .argv = argv };
    return 0;
}

/// Searches standard input line by line as a pipeline's pipe fills, from what a parked call
/// left: `values[0]` selected lines, `values[1]` lines before, `values[2]` set once a chunk
/// held a NUL byte, and `values[3]` lines selected since. A partial last line waits in the
/// pipe for its newline or the end. Once input reads as binary its lines print no more.
fn stream(r: *Run, argv: []const Bytes, show: bool, resumed: ?interp.Resume) Error!u8 {
    assert(argv.len > 0);
    assert(r.o.before == 0);
    const sh = r.sh;
    const o = r.o;
    var v = (resumed orelse interp.Resume{ .tool = grep, .argv = argv }).values;
    const label = o.label;
    const name = if (show) label else null;
    const lines = !(o.count or o.quiet or o.list != 0);
    for (0..std.math.maxInt(u32)) |_| {
        const taken = sh.takeInput();
        const in = sh.input();
        const ended = in == null or jobs.inputEnded(sh);
        const cut = if (ended) taken.len else (std.mem.findScalarLast(u8, taken, '\n') orelse
            std.math.maxInt(usize)) +% 1;
        sh.giveBack(@intCast(taken.len - cut));
        const data = taken[0..cut];
        if (data.len > 0) {
            var chunk = o.*;
            if (o.max) |max| chunk.max = max - v[0];
            r.o = &chunk;
            defer r.o = o;
            r.line_base = v[1];
            const binary = !o.text and std.mem.findScalar(u8, data, 0) != null;
            if (binary and o.skip_binary) return if (v[0] > 0) 0 else 1;
            if (binary) v[2] = 1;
            const count = try search(r, data, name);
            v[0] += count;
            if (v[2] != 0) v[3] += count;
            v[1] += scan.count(data, '\n');
            if (v[2] != 0 and lines) r.out.clearRetainingCapacity();
            try sh.write(1, r.out.items);
            r.out.clearRetainingCapacity();
        }
        const done = (o.quiet and v[0] > 0) or (if (o.max) |max| v[0] >= max else false);
        if (done or ended) break;
        if (jobs.writeBlocks(sh) or jobs.readWaits(sh, .line)) {
            sh.parking = .{ .tool = grep, .argv = argv, .values = v };
            return 0;
        }
    }
    if (v[2] != 0 and lines and v[3] > 0) {
        write(sh, 2, try sh.alloc().print("grep: {s}: binary file matches\n", .{label}));
    }
    try report(r, label, show, v[0]);
    try sh.write(1, r.out.items);
    return if (v[0] > 0) 0 else 1;
}

/// Finishes one input: a binary file's match replaces its lines, then the count or name.
/// Returns whether the input had a selected line.
fn settle(r: *Run, label: Bytes, show: bool, count: u64, binary: bool, mark: usize) Error!bool {
    assert(mark <= r.out.items.len);
    const o = r.o;
    const lines = !(o.count or o.quiet or o.list != 0);
    if (binary and lines and count > 0) {
        // GNU grep 3.11 reports a match in a binary file instead of its lines.
        r.out.shrinkRetainingCapacity(mark);
        try r.sh.write(1, r.out.items);
        r.out.clearRetainingCapacity();
        assert(r.out.items.len == 0);
        const text = try r.sh.alloc().print("grep: {s}: binary file matches\n", .{label});
        write(r.sh, 2, text);
    }
    try report(r, label, show, count);
    return count > 0;
}

fn report(r: *Run, label: Bytes, show: bool, count: u64) Error!void {
    assert(r.sh.frames.items.len <= interp.max_frames);
    assert(r.out.items.len <= max_len);
    const a = r.sh.alloc();
    if (r.o.quiet) return;
    const end: u8 = if (r.o.null_names) 0 else '\n';
    const listed = (r.o.list == 'l' and count > 0) or (r.o.list == 'L' and count == 0);
    if (listed) {
        try paint(r, colorOf(r, "file"), label);
        try r.out.append(a, end);
    } else if (r.o.count and r.o.list == 0) {
        if (show) {
            try paint(r, colorOf(r, "file"), label);
            if (r.o.null_names) try r.out.append(a, 0) else try paint(r, colorOf(r, "se"), ":");
        }
        try r.out.print(a, "{d}\n", .{count});
    }
}
