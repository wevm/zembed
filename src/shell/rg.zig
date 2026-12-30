//! The `rg` command, as ripgrep 15.2.0 behaves when its output is not a terminal: no
//! headings, no line numbers unless asked, and file names when more than one file can
//! match. The walk and its ignore rules live in `walk.zig`. Rust regex syntax becomes the
//! shell's POSIX regular expressions (`regex.zig`), so a match is leftmost-longest where
//! ripgrep's is leftmost-first, and lazy quantifiers act greedily. The file types come
//! from ripgrep's crates/ignore/src/default_types.rs at 15.2.0 (MIT or Unlicense).
//!
//! Real rg searches files on several threads and prints them in any order. This one
//! searches in path order, as `--sort path` does.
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
const types = @import("rg_types.zig");
const Shell = interp.Shell;
const Error = interp.Error;

const Case = enum { sensitive, insensitive, smart };
const Binary = enum { skip, quit, search, text };

const Options = struct {
    patterns: std.ArrayList(Bytes) = .empty,
    pattern_given: bool = false,
    paths: std.ArrayList(Bytes) = .empty,
    case: Case = .sensitive,
    fixed: bool = false,
    word: bool = false,
    line: bool = false,
    invert: bool = false,
    count: bool = false,
    count_matches: bool = false,
    list: bool = false,
    without: bool = false,
    only: bool = false,
    replace: ?Bytes = null,
    max_count: ?u64 = null,
    before: u32 = 0,
    after: u32 = 0,
    number: ?bool = null,
    filename: ?bool = null,
    heading: bool = false,
    column: bool = false,
    vimgrep: bool = false,
    null: bool = false,
    quiet: bool = false,
    no_messages: bool = false,
    files: bool = false,
    sort: enum { none, path, reverse } = .path,
    walk: walk.Options = .{},
    unrestricted: u32 = 0,
    globs: std.ArrayList(Glob) = .empty,
    select: std.ArrayList(Bytes) = .empty,
    negate: std.ArrayList(Bytes) = .empty,
    added: std.ArrayList(Bytes) = .empty,
    multiline: bool = false,
    dotall: bool = false,
    text: bool = false,
    binary: bool = false,
    trim: bool = false,
    max_columns: ?u64 = null,
    preview: bool = false,
    passthru: bool = false,
    null_data: bool = false,
    color: bool = false,
    match_color: Bytes = "\x1b[0m\x1b[1m\x1b[31m",
    type_list: bool = false,
    separator: Bytes = "--",
    no_config: bool = false,
    /// `--json`: one JSON message per line, as ripgrep's JSON printer writes them.
    json: bool = false,
};

/// The counts a `--json` end or summary message reports.
const JsonStats = struct {
    printed: u64 = 0,
    searched: u64 = 0,
    lines: u64 = 0,
    matches: u64 = 0,
    searches: u64 = 0,
    with_match: u64 = 0,
};

const Glob = struct { text: Bytes, fold: bool };

/// The compiled search: the expression and, for each source group, its group number.
const Search = struct { re: regex.Regex, groups: []const u32, names: []const ?Bytes };

const State = struct {
    sh: *Shell,
    a: Allocator,
    o: *Options,
    s: Search,
    out: std.ArrayList(u8) = .empty,
    status: u8 = 1,
    errored: bool = false,
    /// Whether a group printed before, so context groups need a separator.
    printed: bool = false,
    heading_printed: bool = false,
    with_name: bool = false,
    searched: u32 = 0,
    globs: []const Rule = &.{},
    scratch: std.heap.ArenaAllocator,
    /// `--json`: the target's input and whether its begin message went out.
    json_data: Bytes = "",
    json_begun: bool = false,
    json_file: JsonStats = .{},
    json_total: JsonStats = .{},
};

const Rule = struct { re: regex.Regex, negate: bool, glob: bool };

fn say(sh: *Shell, text: Bytes) void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    sh.write(2, text) catch {};
}

fn sayf(sh: *Shell, comptime fmt: []const u8, args: anytype) void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const text = sh.alloc().print("rg: " ++ fmt ++ "\n", args) catch return;
    say(sh, text);
}

const Kind = enum { flag, value };

const shorts = "aiIsSFwxvclonNHqzLU0puh.V";
const short_values = "efgtTCABmrjMEd";

fn number(sh: *Shell, flag_name: Bytes, v: Bytes) ?u64 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    return std.fmt.parseInt(u64, v, 10) catch {
        sayf(sh, "invalid value '{s}' for flag {s}", .{ v, flag_name });
        return null;
    };
}

/// Applies a flag without a value. Returns false for an unknown one.
fn flag(o: *Options, name: Bytes) bool {
    assert(o.patterns.items.len <= max_len);
    assert(o.paths.items.len <= max_len);
    const eql = std.mem.eql;
    const Set = struct { n: Bytes, f: []const u8 };
    const bools = [_]Set{
        .{ .n = "fixed-strings", .f = "fixed" },     .{ .n = "word-regexp", .f = "word" },
        .{ .n = "line-regexp", .f = "line" },        .{ .n = "invert-match", .f = "invert" },
        .{
            .n = "count-matches",
            .f = "count_matches",
        },
        .{ .n = "files-with-matches", .f = "list" },
        .{
            .n = "files-without-match",
            .f = "without",
        },
        .{ .n = "only-matching", .f = "only" },      .{ .n = "heading", .f = "heading" },
        .{ .n = "vimgrep", .f = "vimgrep" },         .{ .n = "null", .f = "null" },
        .{ .n = "quiet", .f = "quiet" },             .{ .n = "no-messages", .f = "no_messages" },
        .{ .n = "files", .f = "files" },             .{ .n = "multiline", .f = "multiline" },
        .{
            .n = "multiline-dotall",
            .f = "dotall",
        },
        .{ .n = "text", .f = "text" },               .{ .n = "binary", .f = "binary" },
        .{ .n = "trim", .f = "trim" },
        .{
            .n = "max-columns-preview",
            .f = "preview",
        },
        .{ .n = "passthru", .f = "passthru" },       .{ .n = "null-data", .f = "null_data" },
        .{ .n = "type-list", .f = "type_list" },     .{ .n = "no-config", .f = "no_config" },
        .{ .n = "count", .f = "count" },             .{ .n = "json", .f = "json" },
    };
    inline for (bools) |b| if (eql(u8, name, b.n)) {
        @field(o, b.f) = true;
        return true;
    };
    return flag2(o, name);
}

fn flag2(o: *Options, name: Bytes) bool {
    assert(o.patterns.items.len <= max_len);
    assert(o.paths.items.len <= max_len);
    const eql = std.mem.eql;
    if (eql(u8, name, "ignore-case")) o.case = .insensitive else if (eql(
        u8,
        name,
        "case-sensitive",
    )) {
        o.case = .sensitive;
    } else if (eql(u8, name, "smart-case")) o.case = .smart else if (eql(u8, name, "line-number")) {
        o.number = true;
    } else if (eql(
        u8,
        name,
        "no-line-number",
    )) o.number = false else if (eql(u8, name, "with-filename")) {
        o.filename = true;
    } else if (eql(u8, name, "no-filename")) o.filename = false else if (eql(u8, name, "column")) {
        o.column = true;
    } else if (eql(u8, name, "no-heading")) o.heading = false else if (eql(u8, name, "hidden")) {
        o.walk.hidden = true;
    } else if (eql(
        u8,
        name,
        "no-hidden",
    )) o.walk.hidden = false else if (eql(u8, name, "no-ignore")) {
        o.walk.vcs = false;
        o.walk.dot = false;
        o.walk.parent = false;
    } else if (eql(
        u8,
        name,
        "no-ignore-vcs",
    )) o.walk.vcs = false else if (eql(u8, name, "no-ignore-dot")) {
        o.walk.dot = false;
    } else if (eql(
        u8,
        name,
        "no-ignore-parent",
    )) o.walk.parent = false else if (eql(u8, name, "no-require-git")) {
        o.walk.require_git = false;
    } else if (eql(u8, name, "unrestricted")) unrestrict(o) else if (eql(u8, name, "pretty")) {
        o.color = true;
        o.heading = true;
        o.number = true;
    } else if (eql(u8, name, "follow") or eql(u8, name, "no-follow")) {
        o.walk.follow = name[0] == 'f';
    } else return eql(u8, name, "line-buffered") or
        eql(u8, name, "block-buffered") or eql(u8, name, "pcre2") or eql(u8, name, "no-pcre2") or
        eql(u8, name, "crlf") or eql(u8, name, "search-zip") or eql(u8, name, "mmap") or
        eql(u8, name, "no-mmap");
    return true;
}

fn unrestrict(o: *Options) void {
    assert(o.patterns.items.len <= max_len);
    assert(o.paths.items.len <= max_len);
    o.unrestricted += 1;
    switch (o.unrestricted) {
        1 => {
            o.walk.vcs = false;
            o.walk.dot = false;
            o.walk.parent = false;
        },
        2 => o.walk.hidden = true,
        else => o.binary = true,
    }
}

fn shortName(c: u8) Bytes {
    return switch (c) {
        'a' => "text",
        'i' => "ignore-case",
        'I' => "no-filename",
        's' => "case-sensitive",
        'S' => "smart-case",
        'F' => "fixed-strings",
        'w' => "word-regexp",
        'x' => "line-regexp",
        'v' => "invert-match",
        'c' => "count",
        'l' => "files-with-matches",
        'o' => "only-matching",
        'n' => "line-number",
        'N' => "no-line-number",
        'H' => "with-filename",
        'q' => "quiet",
        'L' => "follow",
        'U' => "multiline",
        '0' => "null",
        'p' => "pretty",
        'u' => "unrestricted",
        '.' => "hidden",
        'z' => "search-zip",
        'e' => "regexp",
        'f' => "file",
        'g' => "glob",
        't' => "type",
        'T' => "type-not",
        'C' => "context",
        'A' => "after-context",
        'B' => "before-context",
        'm' => "max-count",
        'r' => "replace",
        'j' => "threads",
        'M' => "max-columns",
        'E' => "encoding",
        'd' => "max-depth",
        else => "",
    };
}

/// Applies a flag with a value. Returns null when the value was bad, and false for an
/// unknown flag.
fn valued(sh: *Shell, a: Allocator, o: *Options, name: Bytes, v: Bytes) Error!?bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const eql = std.mem.eql;
    if (eql(u8, name, "regexp")) {
        try o.patterns.append(a, v);
        assert(o.patterns.items.len > 0);
        o.pattern_given = true;
    } else if (eql(u8, name, "file")) {
        const data = if (eql(u8, v, "-")) sh.takeInput() else sh.readPath(a, v) catch {
            sayf(sh, "{s}: No such file or directory (os error 2)", .{v});
            return null;
        };
        var it = std.mem.splitScalar(u8, data, '\n');
        while (it.next()) |p| {
            if (p.len == 0 and it.index == null) break;
            try o.patterns.append(a, p);
        }
        o.pattern_given = true;
    } else if (eql(u8, name, "glob") or eql(u8, name, "iglob")) {
        try o.globs.append(a, .{ .text = v, .fold = name[0] == 'i' });
    } else if (eql(u8, name, "type")) {
        try o.select.append(a, v);
    } else if (eql(u8, name, "type-not")) {
        try o.negate.append(a, v);
    } else if (eql(u8, name, "type-add")) {
        try o.added.append(a, v);
    } else if (eql(u8, name, "replace")) {
        o.replace = v;
    } else if (eql(u8, name, "context-separator")) {
        o.separator = v;
    } else if (eql(u8, name, "colors")) {
        colors(o, v);
    } else return valuedNumber(sh, o, name, v);
    return true;
}

fn colors(o: *Options, spec: Bytes) void {
    assert(o.patterns.items.len <= max_len);
    assert(o.paths.items.len <= max_len);
    const fg = [_]struct { n: Bytes, code: Bytes }{
        .{ .n = "match:fg:blue", .code = "\x1b[0m\x1b[1m\x1b[34m" },
        .{ .n = "match:fg:green", .code = "\x1b[0m\x1b[1m\x1b[32m" },
        .{ .n = "match:fg:red", .code = "\x1b[0m\x1b[1m\x1b[31m" },
        .{ .n = "match:fg:yellow", .code = "\x1b[0m\x1b[1m\x1b[33m" },
        .{ .n = "match:fg:magenta", .code = "\x1b[0m\x1b[1m\x1b[35m" },
        .{ .n = "match:fg:cyan", .code = "\x1b[0m\x1b[1m\x1b[36m" },
    };
    for (fg) |f| if (std.mem.eql(u8, spec, f.n)) {
        o.match_color = f.code;
    };
}

fn valuedNumber(sh: *Shell, o: *Options, name: Bytes, v: Bytes) Error!?bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const eql = std.mem.eql;
    if (eql(u8, name, "color")) {
        o.color = eql(u8, v, "always") or eql(u8, v, "ansi");
        return true;
    }
    if (eql(u8, name, "sort") or eql(u8, name, "sortr")) {
        o.sort = if (eql(u8, v, "none")) .none else if (name.len == 5) .reverse else .path;
        return true;
    }
    if (eql(u8, name, "threads") or eql(u8, name, "encoding") or eql(u8, name, "max-filesize") or
        eql(u8, name, "engine") or eql(u8, name, "path-separator")) return true;
    const n = number(sh, name, v) orelse return null;
    const small: u32 = @intCast(@min(n, std.math.maxInt(u32)));
    if (eql(u8, name, "context")) {
        o.before = small;
        o.after = small;
    } else if (eql(u8, name, "after-context")) {
        o.after = small;
    } else if (eql(u8, name, "before-context")) {
        o.before = small;
    } else if (eql(u8, name, "max-count")) {
        o.max_count = n;
    } else if (eql(u8, name, "max-columns")) {
        o.max_columns = n;
    } else if (eql(u8, name, "max-depth")) {
        o.walk.max_depth = small;
    } else return false;
    return true;
}

fn takesValue(name: Bytes) bool {
    assert(name.len > 0);
    assert(name.len <= max_len);
    const names = [_]Bytes{
        "regexp",            "file",         "glob",        "iglob",          "type",
        "type-not",          "type-add",     "replace",     "context",        "after-context",
        "before-context",    "max-count",    "max-columns", "max-depth",      "threads",
        "sort",              "sortr",        "color",       "colors",         "encoding",
        "context-separator", "max-filesize", "engine",      "path-separator",
    };
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Reads the arguments. Returns an exit status when the command ends here.
fn parseArgs(sh: *Shell, a: Allocator, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var positional: std.ArrayList(Bytes) = .empty;
    var i: u32 = 0;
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
        if (arg[1] == '-') {
            const r = try longArg(sh, a, o, argv, &i);
            if (r) |status| return status;
            continue;
        }
        const r = try shortArgs(sh, a, o, argv, &i);
        if (r) |status| return status;
    }
    if (o.type_list or o.files) {
        try o.paths.appendSlice(a, positional.items);
        return null;
    }
    if (!o.pattern_given) {
        if (positional.items.len == 0) {
            sayf(sh, "ripgrep requires at least one pattern to execute a search", .{});
            return 2;
        }
        try o.patterns.append(a, positional.items[0]);
        try o.paths.appendSlice(a, positional.items[1..]);
    } else try o.paths.appendSlice(a, positional.items);
    return null;
}

fn longArg(sh: *Shell, a: Allocator, o: *Options, argv: []const Bytes, i: *u32) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    const arg = argv[i.*];
    const eq = std.mem.findScalar(u8, arg, '=');
    const name = arg[2 .. eq orelse arg.len];
    assert(name.len <= arg.len);
    if (std.mem.eql(u8, name, "version")) {
        try sh.write(1, "ripgrep 15.2.0\n\nfeatures:+pcre2\n");
        return 0;
    }
    if (std.mem.eql(u8, name, "help")) {
        try texts.write(sh, texts.rg_long);
        return 0;
    }
    if (!takesValue(name)) {
        if (eq == null and flag(o, name)) return null;
        sayf(sh, "unrecognized flag --{s}", .{name});
        return 2;
    }
    const v = if (eq) |e| arg[e + 1 ..] else blk: {
        if (i.* + 1 >= argv.len) {
            sayf(
                sh,
                "missing value for flag --{s}: missing argument for option '--{s}'",
                .{ name, name },
            );
            return 2;
        }
        i.* += 1;
        break :blk argv[i.*];
    };
    const r = try valued(sh, a, o, name, v) orelse return 2;
    assert(r);
    return null;
}

fn shortArgs(sh: *Shell, a: Allocator, o: *Options, argv: []const Bytes, i: *u32) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const arg = argv[i.*];
    var k: u32 = 1;
    while (k < arg.len) : (k += 1) {
        const c = arg[k];
        if (c == 'h') {
            try texts.write(sh, texts.rg_short);
            return 0;
        }
        if (c == 'V') {
            try sh.write(1, "ripgrep 15.2.0\n");
            return 0;
        }
        if (std.mem.findScalar(u8, short_values, c) != null) {
            const v = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
                if (i.* + 1 >= argv.len) {
                    sayf(
                        sh,
                        "missing value for flag -{c}: missing argument for option '-{c}'",
                        .{ c, c },
                    );
                    return 2;
                }
                i.* += 1;
                break :blk argv[i.*];
            };
            _ = try valued(sh, a, o, shortName(c), v) orelse return 2;
            return null;
        }
        if (std.mem.findScalar(u8, shorts, c) == null or !flag(o, shortName(c))) {
            sayf(sh, "unrecognized flag -{c}", .{c});
            return 2;
        }
    }
    return null;
}

/// A parse error at a span of the pattern as ripgrep prints it, inside `(?:` and `)`.
const Fail = struct { msg: Bytes, start: u32, end: u32 };

const Cap = struct { capturing: bool, name: ?Bytes = null };

const Translator = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    caps: std.ArrayList(Cap) = .empty,
    multiline: bool,
    dotall: bool,
    fold: bool = false,

    /// Appends the shell's form of one Rust regex. Returns the error ripgrep reports.
    fn add(t: *Translator, src: Bytes) Allocator.Error!?Fail {
        assert(t.out.items.len <= max_len);
        assert(t.caps.items.len <= max_len);
        var opens: u32 = 0;
        var i: u32 = 0;
        var bracket = false;
        while (i < src.len) : (i += 1) {
            const c = src[i];
            if (c == '\\') {
                if (try t.escape(src, &i, bracket)) |f| return f;
                continue;
            }
            if (bracket) {
                if (c == '[' and i + 1 < src.len and src[i + 1] == ':') {
                    const end = std.mem.findPos(u8, src, i, ":]") orelse src.len - 2;
                    try t.out.appendSlice(t.a, src[i .. end + 2]);
                    i = @intCast(end + 1);
                    continue;
                }
                if (c == ']') bracket = false;
                try t.out.append(t.a, c);
                assert(t.out.items.len > 0);
                continue;
            }
            switch (c) {
                '[' => {
                    bracket = true;
                    try t.out.append(t.a, '[');
                    if (i + 1 < src.len and src[i + 1] == '^') {
                        i += 1;
                        try t.out.append(t.a, '^');
                    }
                    if (i + 1 < src.len and src[i + 1] == ']') {
                        i += 1;
                        try t.out.append(t.a, ']');
                    }
                },
                '(' => if (try t.group(src, &i)) {
                    opens += 1;
                },
                ')' => {
                    if (opens == 0) return .{
                        .msg = "unopened group",
                        .start = i + 3,
                        .end = i + 4,
                    };
                    opens -= 1;
                    try t.out.append(t.a, ')');
                },
                '.' => try t.out.appendSlice(t.a, if (t.dotall) "." else "[^\n]"),
                '?' => if (!lazy(src, i)) try t.out.append(t.a, '?'),
                else => try t.out.append(t.a, c),
            }
        }
        if (opens > 0) return .{ .msg = "unclosed group", .start = 0, .end = 0 };
        if (bracket) return .{ .msg = "unclosed character class", .start = 0, .end = 0 };
        return null;
    }

    /// Opens a group. Returns false for a bare flag group, which opens nothing.
    fn group(t: *Translator, src: Bytes, i: *u32) Allocator.Error!bool {
        assert(t.out.items.len <= max_len);
        assert(t.caps.items.len <= max_len);
        const rest = src[i.* + 1 ..];
        assert(rest.len <= src.len);
        if (rest.len == 0 or rest[0] != '?') {
            try t.caps.append(t.a, .{ .capturing = true });
            try t.out.append(t.a, '(');
            return true;
        }
        if (rest.len > 1 and (rest[1] == 'P' or rest[1] == '<') and
            std.mem.findScalar(u8, rest, '>') != null)
        {
            const open = std.mem.findScalar(u8, rest, '<') orelse 1;
            const close = std.mem.findScalar(u8, rest, '>').?;
            try t.caps.append(t.a, .{ .capturing = true, .name = rest[open + 1 .. close] });
            i.* += @intCast(close + 1);
            try t.out.append(t.a, '(');
            return true;
        }
        const end = std.mem.findAny(u8, rest, ":)") orelse rest.len - 1;
        for (rest[1..end]) |f| switch (f) {
            'i' => t.fold = true,
            's' => t.dotall = true,
            else => {},
        };
        i.* += @intCast(end + 1);
        if (rest[end] == ')') return false;
        try t.caps.append(t.a, .{ .capturing = false });
        try t.out.append(t.a, '(');
        return true;
    }

    fn escape(t: *Translator, src: Bytes, i: *u32, bracket: bool) Allocator.Error!?Fail {
        assert(t.out.items.len <= max_len);
        assert(t.caps.items.len <= max_len);
        const at = i.*;
        if (at + 1 >= src.len) return .{
            .msg = "incomplete escape sequence",
            .start = at + 3,
            .end = at + 4,
        };
        const d = src[at + 1];
        i.* += 1;
        const text: Bytes = switch (d) {
            'd' => if (bracket) "0-9" else "[0-9]",
            'D' => "[^0-9]",
            'w' => if (bracket) "[:alnum:]_" else "\\w",
            's' => if (bracket) "[:space:]" else "\\s",
            'W', 'S', 'b', 'B' => src[at .. at + 2],
            't' => "\t",
            'r' => "\r",
            'A' => "^",
            'z' => "$",
            'n' => blk: {
                if (!t.multiline) return .{ .msg = "\\n", .start = 0, .end = 0 };
                break :blk "\n";
            },
            'p', 'P' => return t.property(src, i),
            'x' => {
                const hex = src[@min(at + 2, src.len)..@min(at + 4, src.len)];
                assert(hex.len <= src.len);
                const v = std.fmt.parseInt(u8, hex, 16) catch
                    return .{ .msg = "invalid hexadecimal", .start = at + 3, .end = at + 5 };
                i.* += 2;
                try t.literal(v);
                return null;
            },
            else => blk: {
                if (std.ascii.isAlphanumeric(d))
                    return .{
                        .msg = "unrecognized escape sequence",
                        .start = at + 3,
                        .end = at + 5,
                    };
                break :blk src[at .. at + 2];
            },
        };
        try t.out.appendSlice(t.a, text);
        return null;
    }

    fn literal(t: *Translator, c: u8) Allocator.Error!void {
        assert(t.out.items.len <= max_len);
        assert(t.caps.items.len <= max_len);
        if (std.mem.findScalar(u8, ".^$+()|{}[]\\*?", c) != null) try t.out.append(t.a, '\\');
        try t.out.append(t.a, c);
    }

    fn property(t: *Translator, src: Bytes, i: *u32) Allocator.Error!?Fail {
        assert(t.out.items.len <= max_len);
        assert(t.caps.items.len <= max_len);
        const at = i.* - 1;
        const name = if (at + 2 < src.len and src[at + 2] == '{') blk: {
            const close = std.mem.findScalarPos(u8, src, at, '}') orelse src.len - 1;
            i.* = @intCast(close);
            break :blk src[at + 3 .. close];
        } else blk: {
            i.* = @min(at + 2, src.len - 1);
            break :blk src[i.*..@min(i.* + 1, src.len)];
        };
        const known = [_]struct { n: Bytes, set: Bytes }{
            .{ .n = "L", .set = "[[:alpha:]]" },  .{ .n = "Letter", .set = "[[:alpha:]]" },
            .{ .n = "N", .set = "[[:digit:]]" },  .{ .n = "Nd", .set = "[[:digit:]]" },
            .{ .n = "Lu", .set = "[[:upper:]]" }, .{ .n = "Ll", .set = "[[:lower:]]" },
        };
        for (known) |k| if (std.mem.eql(u8, k.n, name)) {
            try t.out.appendSlice(t.a, k.set);
            assert(t.out.items.len >= k.set.len);
            return null;
        };
        return .{ .msg = "Unicode property not found", .start = at + 3, .end = i.* + 4 };
    }
};

/// Translates a Perl-style regex, as `grep -P` takes it, into the shell's ERE. Returns
/// null for a pattern the translation rejects.
pub fn perlToEre(a: Allocator, src: Bytes) Allocator.Error!?Bytes {
    assert(src.len <= max_len);
    var t: Translator = .{ .a = a, .multiline = true, .dotall = false };
    if (try t.add(src)) |_| return null;
    assert(t.out.items.len >= 0);
    return t.out.items;
}

fn lazy(src: Bytes, i: u32) bool {
    assert(src.len <= max_len);
    if (i == 0) return false;
    assert(i <= src.len);
    return std.mem.findScalar(u8, "*+?}", src[i - 1]) != null and
        !(i >= 2 and src[i - 2] == '\\');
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

fn quoteFixed(a: Allocator, p: Bytes) Allocator.Error!Bytes {
    assert(p.len <= max_len);
    var out: std.ArrayList(u8) = .empty;
    assert(out.items.len == 0);
    for (p) |c| {
        if (std.mem.findScalar(u8, ".^$+()|{}[]\\*?", c) != null) try out.append(a, '\\');
        try out.append(a, c);
    }
    return out.items;
}

/// Prints a parse error as ripgrep does, with carets under the span.
fn parseError(sh: *Shell, a: Allocator, pattern: Bytes, f: Fail) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (std.mem.eql(u8, f.msg, "\\n")) {
        say(sh, "rg: the literal \"\\n\" is not allowed in a regex\n\n" ++
            "Consider enabling multiline mode with the --multiline flag (or -U for short).\n" ++
            "When multiline mode is enabled, new line characters can be matched.\n");
        return 2;
    }
    const shown = try std.mem.concat(a, u8, &.{ "(?:", pattern, ")" });
    var start = f.start;
    var end = f.end;
    if (end == 0) {
        var stack: std.ArrayList(u32) = .empty;
        var k: u32 = 0;
        while (k < shown.len) : (k += 1) switch (shown[k]) {
            '\\' => k += 1,
            '(' => try stack.append(a, k),
            ')' => _ = stack.pop(),
            else => {},
        };
        start = if (stack.items.len > 0) stack.items[0] else 0;
        end = start + 1;
    }
    var carets: std.ArrayList(u8) = .empty;
    try carets.appendNTimes(a, ' ', start);
    try carets.appendNTimes(a, '^', @max(end, start + 1) - start);
    say(sh, try a.print("rg: regex parse error:\n    {s}\n    {s}\nerror: {s}\n", .{
        shown, carets.items, f.msg,
    }));
    return 2;
}

/// Compiles the patterns into one expression. Returns an exit status on an error.
fn compile(sh: *Shell, a: Allocator, o: *const Options, s: *Search) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var t: Translator = .{ .a = a, .multiline = o.multiline, .dotall = o.dotall };
    var upper = false;
    for (o.patterns.items, 0..) |p, k| {
        if (hasUpper(p)) upper = true;
        if (k > 0) try t.out.append(a, '|');
        try t.out.append(a, '(');
        assert(t.out.items.len > 0);
        try t.caps.append(a, .{ .capturing = false });
        if (o.line) try t.out.append(a, '^');
        if (o.word) try t.out.appendSlice(a, "\\b(");
        if (o.word) try t.caps.append(a, .{ .capturing = false });
        const text = if (o.fixed) try quoteFixed(a, p) else p;
        if (try t.add(text)) |f| return try parseError(sh, a, text, f);
        if (o.word) try t.out.appendSlice(a, ")\\b");
        if (o.line) try t.out.append(a, '$');
        try t.out.append(a, ')');
    }
    if (o.patterns.items.len == 0) try t.out.appendSlice(a, "()");
    const fold = t.fold or switch (o.case) {
        .sensitive => false,
        .insensitive => true,
        .smart => !upper,
    };
    s.re = regex.compile(a, t.out.items, fold) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            sayf(sh, "regex parse error:\n    {s}\nerror: unsupported", .{o.patterns.items[0]});
            return 2;
        },
    };
    var groups: std.ArrayList(u32) = .empty;
    var names: std.ArrayList(?Bytes) = .empty;
    for (t.caps.items, 1..) |c, g| if (c.capturing) {
        try groups.append(a, @intCast(g));
        try names.append(a, c.name);
    };
    s.groups = groups.items;
    s.names = names.items;
    return null;
}

/// Returns the globs of a file type, or null for an unknown one. Types from `--type-add`
/// come first, so they extend or override the defaults.
fn typeGlobs(a: Allocator, o: *const Options, name: Bytes) Allocator.Error!?[]const Bytes {
    assert(o.patterns.items.len <= max_len);
    assert(o.paths.items.len <= max_len);
    var globs: std.ArrayList(Bytes) = .empty;
    for (o.added.items) |def| {
        const colon = std.mem.findScalar(u8, def, ':') orelse continue;
        if (std.mem.eql(u8, def[0..colon], name)) try globs.append(a, def[colon + 1 ..]);
    }
    var it = std.mem.splitScalar(u8, try typeText(a), '\n');
    while (it.next()) |line| {
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        if (!std.mem.eql(u8, line[0..colon], name)) continue;
        var g = std.mem.splitSequence(u8, line[colon + 2 ..], ", ");
        while (g.next()) |x| try globs.append(a, x);
    }
    if (globs.items.len == 0) return null;
    assert(globs.items.len != 0);
    return globs.items;
}

/// Builds the glob and type rules. Returns an exit status on an error.
fn rules(sh: *Shell, a: Allocator, o: *const Options, out: *std.ArrayList(Rule)) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    for (o.globs.items) |g| {
        const negate = g.text.len > 0 and g.text[0] == '!';
        const text = if (negate) g.text[1..] else g.text;
        if (text.len == 0) continue;
        assert(text.len != 0);
        const re = walk.compileGlob(a, text, g.fold) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                sayf(
                    sh,
                    "error parsing glob '{s}': unclosed character class; missing ']'",
                    .{text},
                );
                return 2;
            },
        };
        try out.append(a, .{ .re = re, .negate = negate, .glob = true });
    }
    for ([_][]const Bytes{ o.select.items, o.negate.items }, 0..) |list, k| for (list) |name| {
        const globs = try typeGlobs(a, o, name) orelse {
            sayf(sh, "unrecognized file type: {s}", .{name});
            return 2;
        };
        for (globs) |g| {
            const re = walk.compileGlob(a, g, false) catch continue;
            try out.append(a, .{ .re = re, .negate = k == 1, .glob = false });
        }
    };
    return null;
}

/// Reports whether a walked file passes the glob and type rules. `rel` is its path below
/// the search root. The last glob that matches decides, and a file no glob matches passes
/// only when every glob negates. A selected type must match, and a negated one must not.
fn allowed(st: *State, rel: Bytes) Error!bool {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    const a = st.scratch.allocator();
    defer _ = st.scratch.reset(.retain_capacity);
    var globbed: ?bool = null;
    var white = false;
    var selected = false;
    var selects = false;
    for (st.globs) |r| {
        if (r.glob and !r.negate) white = true;
        if (!r.glob and !r.negate) selects = true;
        if (!try matchPath(a, r, rel)) continue;
        if (r.glob) {
            globbed = !r.negate;
        } else if (r.negate) return false else selected = true;
    }
    if (globbed) |g| {
        if (!g) return false;
    } else if (white) return false;
    return !selects or selected;
}

fn matchPath(a: Allocator, r: Rule, rel: Bytes) Error!bool {
    assert(rel.len <= max_len);
    if (try regex.search(a, r.re, rel) != null) return true;
    if (!r.negate) return false;
    var end = rel.len;
    assert(r.negate);
    for (0..rel.len) |_| {
        end = std.mem.findScalarLast(u8, rel[0..end], '/') orelse return false;
        if (try regex.search(a, r.re, rel[0..end]) != null) return true;
    }
    return false;
}

/// One input to search: its printed name, where to read it, and whether the command line
/// named it, which searches binary files up to their first match.
const Target = struct { shown: Bytes, path: ?Bytes, explicit: bool };

/// Lists what to search, in order. Reports a missing path and marks the state errored.
fn targets(st: *State, out: *std.ArrayList(Target)) Error!void {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    const sh = st.sh;
    const a = st.a;
    const o = st.o;
    if (o.paths.items.len == 0) {
        if (sh.stdinReadable() and !o.files) return out.append(
            a,
            .{ .shown = "<stdin>", .path = null, .explicit = true },
        );
        st.with_name = true;
        return walkRoot(st, out, "", "");
    }
    st.with_name = o.paths.items.len > 1;
    for (o.paths.items) |p| {
        if (std.mem.eql(u8, p, "-")) {
            try out.append(a, .{ .shown = "<stdin>", .path = null, .explicit = true });
            assert(out.items.len > 0);
        } else if (sh.isDir(a, p)) {
            st.with_name = true;
            try walkRoot(st, out, p, p);
        } else if (sh.exists(a, p) or sh.openFd(p) != null) {
            try out.append(a, .{ .shown = p, .path = p, .explicit = true });
        } else {
            // ripgrep names the operation when the path is the only one. `-q` keeps messages.
            if (!o.no_messages and o.paths.items.len == 1) {
                sayf(
                    sh,
                    "{s}: IO error for operation on {s}: No such file or directory (os error 2)",
                    .{ p, p },
                );
            } else if (!o.no_messages) sayf(sh, "{s}: No such file or directory (os error 2)", .{p});
            st.errored = true;
        }
    }
}

fn walkRoot(st: *State, out: *std.ArrayList(Target), root: Bytes, shown: Bytes) Error!void {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    const a = st.a;
    var entries: std.ArrayList(walk.Entry) = .empty;
    try walk.walk(st.sh, a, root, shown, &st.o.walk, &entries);
    const skip = if (shown.len == 0) 0 else shown.len + @intFromBool(shown[shown.len - 1] != '/');
    var list: std.ArrayList(Target) = .empty;
    for (entries.items) |e| {
        // ripgrep skips a symbolic link it does not follow.
        if (e.link) continue;
        if (!try allowed(st, e.path[@min(skip, e.path.len)..])) continue;
        try list.append(a, .{ .shown = e.path, .path = e.path, .explicit = false });
        assert(list.items.len > 0);
    }
    if (st.o.sort == .reverse) std.mem.reverse(Target, list.items);
    try out.appendSlice(a, list.items);
}

/// Writes the buffered output. Returns false once the reader closed its pipe, which ends
/// rg with status 0, as ripgrep ignores SIGPIPE and stops at the broken pipe.
fn flush(st: *State) bool {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    if (st.out.items.len == 0) return true;
    st.sh.write(1, st.out.items) catch return false;
    st.out.clearRetainingCapacity();
    if (st.sh.signal == 13) {
        st.sh.signal = 0;
        return false;
    }
    return true;
}

fn put(st: *State, text: Bytes) Error!void {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    try st.out.appendSlice(st.a, text);
}

fn colored(st: *State, code: Bytes, text: Bytes) Error!void {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    if (st.o.color) try put(st, code);
    try put(st, text);
    if (st.o.color) try put(st, "\x1b[0m");
}

/// Prints the path, line and column fields before a line.
fn prefix(st: *State, t: Target, line: u64, col: ?u64, sep: u8) Error!void {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    const o = st.o;
    const name = o.vimgrep or (o.filename orelse st.with_name);
    if (name and !o.heading) {
        try colored(st, "\x1b[0m\x1b[35m", t.shown);
        try st.out.append(st.a, if (o.null) 0 else sep);
        assert(st.out.items.len > 0);
    }
    if (o.number orelse (o.column or o.vimgrep)) {
        try colored(st, "\x1b[0m\x1b[32m", try st.a.print("{d}", .{line}));
        try st.out.append(st.a, sep);
    }
    if (col) |c| if (o.column or o.vimgrep) {
        try put(st, try st.a.print("{d}", .{c}));
        try st.out.append(st.a, sep);
    };
}

/// Returns every match in a line, after one another.
fn matches(st: *State, line: Bytes) Error![]const []const ?regex.Span {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    const a = st.scratch.allocator();
    var list: std.ArrayList([]const ?regex.Span) = .empty;
    var from: u32 = 0;
    for (0..line.len + 1) |_| {
        if (from > line.len) break;
        const caps = try regex.searchAt(a, st.s.re, line, from) orelse break;
        const m = caps[0].?;
        assert(m.start <= m.end);
        assert(m.end <= line.len);
        try list.append(a, caps);
        from = if (m.end > m.start) m.end else m.end + 1;
    }
    return list.items;
}

/// Expands `$0`, `$N`, `${N}`, `${name}` and `$$` in the replacement.
fn expand(st: *State, out: *std.ArrayList(u8), line: Bytes, caps: []const ?regex.Span) Error!void {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    const a = st.scratch.allocator();
    const r = st.o.replace.?;
    var i: u32 = 0;
    while (i < r.len) : (i += 1) {
        if (r[i] != '$' or i + 1 >= r.len) {
            try out.append(a, r[i]);
            assert(out.items.len > 0);
            continue;
        }
        if (r[i + 1] == '$') {
            try out.append(a, '$');
            i += 1;
            continue;
        }
        const braced = r[i + 1] == '{';
        const begin = i + 1 + @intFromBool(braced);
        var end = begin;
        while (end < r.len and (std.ascii.isAlphanumeric(r[end]) or r[end] == '_')) end += 1;
        const name = r[begin..end];
        i = if (braced and end < r.len and r[end] == '}') end else end - 1;
        const group: ?u32 = if (std.fmt.parseInt(u32, name, 10)) |n|
            if (n == 0) 0 else if (n <= st.s.groups.len) st.s.groups[n - 1] else null
        else |_| for (st.s.names, 0..) |nm, k| {
            if (nm != null and std.mem.eql(u8, nm.?, name)) break st.s.groups[k];
        } else null;
        const g = group orelse continue;
        if (g < caps.len) if (caps[g]) |span| try out.appendSlice(a, line[span.start..span.end]);
    }
}

/// Prints one line, a match when `hit` holds and context otherwise.
fn printLine(st: *State, t: Target, number_: u64, line: Bytes, hit: bool) Error!void {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    const o = st.o;
    if (o.json) return jsonLine(st, t, number_, line, hit);
    const a = st.scratch.allocator();
    const sep: u8 = if (hit) ':' else '-';
    const term: u8 = if (o.null_data) 0 else '\n';
    const found = if (hit and (o.only or o.vimgrep or o.column or o.replace != null or o.color))
        try matches(st, line)
    else
        &.{};
    if (hit and (o.only or o.vimgrep)) {
        for (found) |caps| {
            const m = caps[0].?;
            try prefix(st, t, number_, m.start + 1, sep);
            if (o.vimgrep and !o.only) {
                try put(st, line);
            } else if (o.replace != null) {
                var r: std.ArrayList(u8) = .empty;
                try expand(st, &r, line, caps);
                try put(st, r.items);
            } else try colored(st, o.match_color, line[m.start..m.end]);
            try st.out.append(st.a, term);
            assert(st.out.items.len > 0);
        }
        return;
    }
    const col: ?u64 = if (found.len > 0) found[0][0].?.start + 1 else if (hit) null else null;
    try prefix(st, t, number_, col, sep);
    var text = line;
    if (o.trim) text = std.mem.trimStart(u8, text, " \t");
    if (o.max_columns) |m| if (text.len > m) {
        if (o.preview) {
            try put(st, text[0..@intCast(m)]);
            try put(st, " [... omitted end of long line]");
        } else try put(
            st,
            if (hit) "[Omitted long matching line]" else "[Omitted long context line]",
        );
        try st.out.append(st.a, term);
        return;
    };
    if (hit and o.replace != null) {
        var r: std.ArrayList(u8) = .empty;
        var last: u32 = 0;
        for (found) |caps| {
            const m = caps[0].?;
            try r.appendSlice(a, line[last..m.start]);
            try expand(st, &r, line, caps);
            last = m.end;
        }
        try r.appendSlice(a, line[last..]);
        text = r.items;
    } else if (hit and o.color and found.len > 0) {
        var last: u32 = 0;
        for (found) |caps| {
            const m = caps[0].?;
            try put(st, line[last..m.start]);
            try colored(st, o.match_color, line[m.start..m.end]);
            last = m.end;
        }
        text = line[last..];
    }
    try put(st, text);
    try st.out.append(st.a, term);
}

/// The matching lines and the matches of one input.
const Counts = struct { lines: u64, hits: u64 };

const Lines = struct {
    data: Bytes,
    term: u8,
    pos: u32 = 0,
    n: u64 = 0,

    fn next(l: *Lines) ?Bytes {
        assert(l.pos <= l.data.len + 1);
        assert(l.data.len <= max_len);
        if (l.pos >= l.data.len) return null;
        const end = std.mem.findScalarPos(u8, l.data, l.pos, l.term) orelse l.data.len;
        const line = l.data[l.pos..end];
        assert(end <= l.data.len);
        l.pos = @intCast(end + 1);
        l.n += 1;
        return line;
    }
};

/// Prints the `count` lines that `at` has passed last. It walks back only over lines it prints.
fn printBefore(st: *State, t: Target, at: Lines, count: u32) Error!void {
    assert(count <= at.n);
    var it = at;
    for (0..count) |_| {
        const k = std.mem.findScalarLast(u8, it.data[0 .. it.pos - 1], it.term);
        it.pos = if (k) |end| @intCast(end + 1) else 0;
    }
    it.n -= count;
    for (0..count) |_| {
        const line = it.next().?;
        try printLine(st, t, it.n, line, false);
    }
    assert(it.n == at.n);
}

/// Searches one input line by line. Returns the matching lines and matches.
fn searchLines(st: *State, t: Target, data: Bytes, print: bool) Error!Counts {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    const o = st.o;
    var it: Lines = .{ .data = data, .term = if (o.null_data) 0 else '\n' };
    var lines: u64 = 0;
    var hits: u64 = 0;
    var last: ?u64 = null;
    var after: u32 = 0;
    const context = o.before > 0 or o.after > 0;
    for (0..data.len + 1) |_| {
        const from = it.pos;
        const line = it.next() orelse break;
        defer _ = st.scratch.reset(.retain_capacity);
        if (o.max_count) |m| if (lines >= m and after == 0) break;
        const capped = if (o.max_count) |m| lines >= m else false;
        const found = !capped and (try regex.search(
            st.scratch.allocator(),
            st.s.re,
            line,
        ) != null) != o.invert;
        if (found) {
            lines += 1;
            if (o.count_matches) hits += (try matches(st, line)).len;
            if (o.quiet) return .{ .lines = lines, .hits = hits };
        }
        if (!print) continue;
        if (found or o.passthru) {
            const before: u32 = @intCast(@min(o.before, it.n - 1 - (last orelse 0)));
            const gap = last == null or it.n - before > last.? + 1;
            if (context and st.printed and gap and !o.json) {
                try put(st, o.separator);
                try put(st, "\n");
            }
            const passed: Lines = .{ .data = data, .term = it.term, .pos = from, .n = it.n - 1 };
            try printBefore(st, t, passed, before);
            try printLine(st, t, it.n, line, found);
            st.printed = true;
            last = it.n;
            after = if (found) o.after else after;
        } else if (after > 0) {
            try printLine(st, t, it.n, line, false);
            last = it.n;
            after -= 1;
        }
        if (st.out.items.len > 1 << 16 and !flush(st)) return error.Discard;
    }
    return .{ .lines = lines, .hits = hits };
}

/// Searches the whole input at once for `-U`, printing each line a match touches, or with
/// `-o` each match.
fn searchMultiline(st: *State, t: Target, data: Bytes, print: bool) Error!Counts {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    const o = st.o;
    const found = try matches(st, data);
    var shown_to: u32 = 0;
    var lines: u64 = 0;
    // The matches ascend, so each looks only at the text since the one before it.
    var seen: usize = 0;
    var start: usize = 0;
    var end: usize = 0;
    var newlines: u64 = 0;
    for (found) |caps| {
        const m = caps[0].?;
        if (m.end == m.start and found.len > 1) continue;
        const last = if (m.end > m.start) m.end - 1 else m.end;
        if (std.mem.findScalarLast(u8, data[seen..m.start], '\n')) |k| start = seen + k + 1;
        if (end <= last) end = std.mem.findScalarPos(u8, data, last, '\n') orelse data.len;
        assert(start <= m.start);
        assert(end <= data.len);
        newlines += std.mem.count(u8, data[seen..m.start], "\n");
        seen = m.start;
        const n = newlines + 1;
        // A second match on the last line shown adds no line.
        const uncounted = data[@min(@max(m.start, shown_to), last)..last];
        if (shown_to <= end) lines += std.mem.count(u8, uncounted, "\n") + 1;
        if (!print) continue;
        if (o.only) {
            try prefix(st, t, n, m.start - start + 1, ':');
            try put(st, data[m.start..m.end]);
            try put(st, "\n");
            continue;
        }
        if (end + 1 <= shown_to) continue;
        const from = @max(start, shown_to);
        var it: Lines = .{
            .data = data[0..end],
            .term = '\n',
            .pos = @intCast(from),
            .n = newlines + std.mem.count(u8, data[start..from], "\n"),
        };
        for (0..data.len + 1) |_| {
            const line = it.next() orelse break;
            try prefix(st, t, it.n, null, ':');
            try put(st, line);
            try put(st, "\n");
        }
        shown_to = @intCast(end + 1);
    }
    if (found.len == 1 and found[0][0].?.start == found[0][0].?.end) return .{
        .lines = 0,
        .hits = 0,
    };
    return .{ .lines = lines, .hits = found.len };
}

/// Reads and searches one target, then prints its count, its name, or its lines.
fn searchTarget(st: *State, t: Target) Error!void {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    const sh = st.sh;
    const o = st.o;
    const data = if (t.path) |p| sh.readPath(st.a, p) catch return else sh.takeInput();
    st.searched += 1;
    if (o.json) return jsonTarget(st, t, data);
    const nul = if (o.text or o.null_data) null else std.mem.findScalar(u8, data, 0);
    if (nul != null and !t.explicit and !o.binary) return;
    const lines_only = o.count or o.count_matches or o.list or o.without or o.quiet or nul != null;
    const print = !lines_only and !(o.heading and false);
    if (print and o.heading and (o.filename orelse st.with_name)) {
        const r = if (o.multiline) try searchMultiline(
            st,
            t,
            data,
            false,
        ) else try searchLines(st, t, data, false);
        if (r.lines == 0) return;
        assert(r.lines != 0);
        if (st.heading_printed) try put(st, "\n");
        st.heading_printed = true;
        try colored(st, "\x1b[0m\x1b[35m", t.shown);
        try put(st, "\n");
    }
    const r = if (o.multiline) try searchMultiline(
        st,
        t,
        data,
        print,
    ) else try searchLines(st, t, data, print);
    if (r.lines > 0) st.status = 0;
    const name = o.filename orelse st.with_name;
    if (nul) |k| {
        if (r.lines == 0) return;
        if (name) try put(st, t.shown) else {}
        if (name) try put(st, ": ");
        try put(
            st,
            try st.a.print("binary file matches (found \"\\0\" byte around offset {d})\n", .{k}),
        );
        return;
    }
    const end: Bytes = if (o.null) "\x00" else "\n";
    if (o.list and r.lines > 0 or o.without and r.lines == 0) {
        try put(st, t.shown);
        try put(st, end);
    } else if ((o.count or o.count_matches) and r.lines > 0) {
        if (name) {
            try put(st, t.shown);
            try put(st, if (o.null) "\x00" else ":");
        }
        try put(st, try st.a.print("{d}\n", .{if (o.count_matches) r.hits else r.lines}));
    }
    if (o.without) st.status = if (r.lines == 0) 0 else st.status;
}

/// Searches one target for `--json`: a begin message before its first line, a message per
/// line, and an end message with its counts.
fn jsonTarget(st: *State, t: Target, data: Bytes) Error!void {
    assert(st.o.json);
    assert(data.len <= max_len);
    st.json_data = data;
    st.json_begun = false;
    st.json_file = .{ .searched = data.len, .searches = 1 };
    const r = try searchLines(st, t, data, true);
    st.json_file.lines = r.lines;
    if (r.lines > 0) {
        st.status = 0;
        st.json_file.with_match = 1;
    }
    const f = st.json_file;
    if (st.json_begun) {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(st.a, "{\"type\":\"end\",\"data\":{\"path\":");
        try jsonData(st.a, &out, t.shown);
        try out.print(st.a, ",\"binary_offset\":null,\"stats\":{{\"elapsed\":{s},", .{elapsed});
        try out.print(st.a, "\"searches\":1,\"searches_with_match\":{d},", .{f.with_match});
        const sizes = "\"bytes_searched\":{d},\"bytes_printed\":{d},";
        try out.print(st.a, sizes, .{ f.searched, f.printed });
        const counts = "\"matched_lines\":{d},\"matches\":{d}}}}}}}\n";
        try out.print(st.a, counts, .{ f.lines, f.matches });
        try put(st, out.items);
    }
    const total = &st.json_total;
    total.printed += f.printed;
    total.searched += f.searched;
    total.lines += f.lines;
    total.matches += f.matches;
    total.searches += 1;
    total.with_match += f.with_match;
}

/// The elapsed time a `--json` message reports. The runtime's clock does not advance.
const elapsed = "{\"secs\":0,\"nanos\":0,\"human\":\"0.000000s\"}";

/// Writes one line as a `--json` match or context message.
fn jsonLine(st: *State, t: Target, n: u64, line: Bytes, hit: bool) Error!void {
    assert(st.o.json);
    assert(line.len <= max_len);
    const a = st.a;
    var out: std.ArrayList(u8) = .empty;
    if (!st.json_begun) {
        st.json_begun = true;
        try out.appendSlice(a, "{\"type\":\"begin\",\"data\":{\"path\":");
        try jsonData(a, &out, t.shown);
        try out.appendSlice(a, "}}\n");
    }
    const at = @intFromPtr(line.ptr) - @intFromPtr(st.json_data.ptr);
    const ends = at + line.len < st.json_data.len;
    const kind: Bytes = if (hit) "match" else "context";
    try out.print(a, "{{\"type\":\"{s}\",\"data\":{{\"path\":", .{kind});
    try jsonData(a, &out, t.shown);
    try out.appendSlice(a, ",\"lines\":");
    try jsonData(a, &out, st.json_data[at .. at + line.len + @intFromBool(ends)]);
    if (st.o.number orelse true) {
        try out.print(a, ",\"line_number\":{d}", .{n});
    } else try out.appendSlice(a, ",\"line_number\":null");
    try out.print(a, ",\"absolute_offset\":{d},\"submatches\":[", .{at});
    if (hit and !st.o.invert) try jsonMatches(st, &out, line);
    try out.appendSlice(a, "]}}\n");
    st.json_file.printed += out.items.len;
    try put(st, out.items);
}

/// Writes the submatches of a matching line, each with its replacement under `-r`.
fn jsonMatches(st: *State, out: *std.ArrayList(u8), line: Bytes) Error!void {
    assert(st.o.json);
    assert(line.len <= max_len);
    const found = try matches(st, line);
    for (found, 0..) |caps, k| {
        const m = caps[0].?;
        if (k > 0) try out.append(st.a, ',');
        try out.appendSlice(st.a, "{\"match\":");
        try jsonData(st.a, out, line[m.start..m.end]);
        if (st.o.replace != null) {
            var r: std.ArrayList(u8) = .empty;
            try expand(st, &r, line, caps);
            try out.appendSlice(st.a, ",\"replacement\":");
            try jsonData(st.a, out, r.items);
        }
        try out.print(st.a, ",\"start\":{d},\"end\":{d}}}", .{ m.start, m.end });
    }
    st.json_file.matches += found.len;
}

/// Writes bytes as ripgrep's JSON data object: `text` when they are UTF-8, else `bytes` in
/// base64.
fn jsonData(a: Allocator, out: *std.ArrayList(u8), bytes: Bytes) Error!void {
    assert(bytes.len <= max_len);
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        const enc = std.base64.standard.Encoder;
        const buf = try a.alloc(u8, enc.calcSize(bytes.len));
        try out.print(a, "{{\"bytes\":\"{s}\"}}", .{enc.encode(buf, bytes)});
        return;
    }
    try out.appendSlice(a, "{\"text\":\"");
    for (bytes) |c| switch (c) {
        '"' => try out.appendSlice(a, "\\\""),
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        '\t' => try out.appendSlice(a, "\\t"),
        8 => try out.appendSlice(a, "\\b"),
        12 => try out.appendSlice(a, "\\f"),
        0...7, 11, 14...31 => try out.print(a, "\\u{x:0>4}", .{c}),
        else => try out.append(a, c),
    };
    try out.appendSlice(a, "\"}");
}

/// Writes the `--json` summary message with the counts of every target.
fn jsonSummary(st: *State) Error!void {
    assert(st.o.json);
    assert(st.json_total.searches <= st.searched);
    const f = st.json_total;
    var out: std.ArrayList(u8) = .empty;
    try out.print(st.a, "{{\"data\":{{\"elapsed_total\":{s},\"stats\":{{", .{elapsed});
    const sizes = "\"bytes_printed\":{d},\"bytes_searched\":{d},";
    try out.print(st.a, sizes, .{ f.printed, f.searched });
    try out.print(st.a, "\"elapsed\":{s},\"matched_lines\":{d},", .{ elapsed, f.lines });
    try out.print(st.a, "\"matches\":{d},\"searches\":{d},", .{ f.matches, f.searches });
    const tail = "\"searches_with_match\":{d}}}}},\"type\":\"summary\"}}\n";
    try out.print(st.a, tail, .{f.with_match});
    try put(st, out.items);
}

/// Joins the continued lines of the type table, one type per line.
fn typeText(a: Allocator) Allocator.Error!Bytes {
    var out: std.ArrayList(u8) = .empty;
    assert(types.text.len > 0);
    var it = std.mem.splitScalar(u8, types.text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "  ")) {
            try out.append(a, ' ');
            try out.appendSlice(a, line[2..]);
            continue;
        }
        if (out.items.len > 0) try out.append(a, '\n');
        try out.appendSlice(a, line);
    }
    assert(out.items.len <= types.text.len);
    return out.items;
}

fn typeList(st: *State) Error!u8 {
    assert(st.status <= 2);
    assert(st.sh.frames.items.len <= interp.max_frames);
    var it = std.mem.splitScalar(u8, try typeText(st.a), '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        try put(st, line);
        try put(st, "\n");
    }
    _ = flush(st);
    return 0;
}

/// Prepends the arguments of the file `RIPGREP_CONFIG_PATH` names.
fn config(sh: *Shell, a: Allocator, argv: []const Bytes) Error![]const Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    for (argv) |arg| if (std.mem.eql(u8, arg, "--no-config")) return argv;
    const path = sh.scalar("RIPGREP_CONFIG_PATH") orelse return argv;
    if (path.len == 0) return argv;
    assert(path.len != 0);
    const text = sh.readPath(a, path) catch {
        sayf(
            sh,
            "failed to read the file specified in RIPGREP_CONFIG_PATH: {s}: " ++
                "No such file or directory (os error 2)",
            .{path},
        );
        return argv;
    };
    var list: std.ArrayList(Bytes) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        try list.append(a, line);
    }
    try list.appendSlice(a, argv);
    return list.items;
}

/// Runs `rg` with its arguments.
pub fn rg(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    var arena: std.heap.ArenaAllocator = .init(sh.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var o: Options = .{};
    const args = try config(sh, a, argv[1..]);
    if (try parseArgs(sh, a, args, &o)) |status| return status;
    var st: State = .{ .sh = sh, .a = a, .o = &o, .s = undefined, .scratch = .init(sh.gpa) };
    defer st.scratch.deinit();
    if (o.type_list) return typeList(&st);
    var list: std.ArrayList(Rule) = .empty;
    if (try rules(sh, a, &o, &list)) |status| return status;
    st.globs = list.items;
    if (!o.files) if (try compile(sh, a, &o, &st.s)) |status| return status;
    var ts: std.ArrayList(Target) = .empty;
    try targets(&st, &ts);
    if (o.files) {
        for (ts.items) |t| {
            try put(&st, t.shown);
            try put(&st, if (o.null) "\x00" else "\n");
        }
        _ = flush(&st);
        return if (st.errored) 2 else if (ts.items.len > 0) 0 else 1;
    }
    for (ts.items) |t| {
        searchTarget(&st, t) catch |e| switch (e) {
            error.Discard => return 0,
            else => return e,
        };
        if (o.quiet and st.status == 0) return 0;
        if (!flush(&st)) return 0;
    }
    if (o.json) try jsonSummary(&st);
    _ = flush(&st);
    if (st.searched == 0 and !st.errored and o.paths.items.len == 0) {
        say(sh, "rg: No files were searched, which means ripgrep probably applied a " ++
            "filter you didn't expect.\n" ++
            "Running with --debug will show why files are being skipped.\n");
        return 2;
    }
    if (st.errored) return 2;
    return st.status;
}
