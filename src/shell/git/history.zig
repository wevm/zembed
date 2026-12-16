//! `git log` and `git show`: commit walks, the medium, short, oneline and custom formats
//! of Documentation/pretty-formats.txt, and the patches of a commit against its parent.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const git = @import("git.zig");
const object = @import("object.zig");
const work = @import("work.zig");
const patch = @import("patch.zig");
const revs = @import("revs.zig");
const clock = @import("../clock.zig");
const changes = @import("changes.zig");
const Ctx = git.Ctx;
const Repo = git.Repo;
const Error = git.Error;
const Oid = object.Oid;

const Pretty = union(enum) { medium, short, full, oneline, raw_format: Bytes };

const DateStyle = enum { default, short, iso, iso_strict, unix, raw, rfc };

const Diffs = enum { none, patch, stat, name_only, name_status };

const Options = struct {
    pretty: Pretty = .medium,
    /// `format:` separates entries, `tformat:` and `--format` end each one.
    separator: bool = false,
    abbrev: bool = false,
    date: DateStyle = .default,
    max: ?u32 = null,
    reverse: bool = false,
    diffs: Diffs = .none,
    revs: std.ArrayList(Bytes) = .empty,
    paths: std.ArrayList(Bytes) = .empty,
};

fn eq(x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.eql(u8, x, y);
}

/// Reads `--pretty=X` and `--format=X`.
fn setPretty(o: *Options, value: Bytes, format_flag: bool) void {
    assert(value.len <= max_len);
    o.separator = false;
    if (eq(value, "oneline")) {
        o.pretty = .oneline;
    } else if (eq(value, "short")) {
        o.pretty = .short;
    } else if (eq(value, "medium")) {
        o.pretty = .medium;
    } else if (eq(value, "full")) {
        o.pretty = .full;
    } else if (std.mem.startsWith(u8, value, "format:")) {
        o.pretty = .{ .raw_format = value[7..] };
        o.separator = !format_flag;
    } else if (std.mem.startsWith(u8, value, "tformat:")) {
        o.pretty = .{ .raw_format = value[8..] };
    } else o.pretty = .{ .raw_format = value };
    assert(o.max == null or o.max.? <= max_len);
}

fn parseArgs(c: *Ctx, args: []const Bytes, o: *Options) Error!?u8 {
    assert(args.len > 0);
    var dash = false;
    var i: u32 = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (dash) {
            try o.paths.append(c.a, arg);
        } else if (eq(arg, "--")) {
            dash = true;
        } else if (eq(arg, "-n") and i + 1 < args.len) {
            i += 1;
            o.max = std.fmt.parseInt(u32, args[i], 10) catch return c.fatal(
                "'{s}': not an integer",
                .{args[i]},
            );
        } else if (std.mem.startsWith(u8, arg, "--max-count=")) {
            o.max = std.fmt.parseInt(u32, arg[12..], 10) catch return 128;
        } else if (arg.len > 1 and arg[0] == '-' and std.ascii.isDigit(arg[1])) {
            o.max = std.fmt.parseInt(u32, arg[1..], 10) catch return 128;
        } else if (std.mem.startsWith(u8, arg, "-n") and arg.len > 2) {
            o.max = std.fmt.parseInt(u32, arg[2..], 10) catch return 128;
        } else if (eq(arg, "--oneline")) {
            o.pretty = .oneline;
            o.abbrev = true;
        } else if (std.mem.startsWith(u8, arg, "--pretty=")) {
            setPretty(o, arg[9..], false);
        } else if (std.mem.startsWith(u8, arg, "--format=")) {
            setPretty(o, arg[9..], true);
        } else if (std.mem.startsWith(u8, arg, "--date=")) {
            o.date = std.meta.stringToEnum(DateStyle, dateName(arg[7..])) orelse .default;
        } else if (eq(arg, "--abbrev-commit")) {
            o.abbrev = true;
        } else if (eq(arg, "--reverse")) {
            o.reverse = true;
        } else if (try diffFlag(o, arg)) {
            continue;
        } else if (arg.len > 0 and arg[0] != '-') try o.revs.append(c.a, arg);
    }
    assert(i >= args.len);
    return null;
}

fn dateName(text: Bytes) Bytes {
    assert(text.len <= max_len);
    assert(text.len < max_len);
    if (eq(text, "iso-strict") or eq(text, "iso8601-strict")) return "iso_strict";
    if (eq(text, "iso8601")) return "iso";
    if (eq(text, "rfc2822")) return "rfc";
    return text;
}

fn diffFlag(o: *Options, arg: Bytes) Error!bool {
    assert(arg.len <= max_len);
    assert(o.revs.items.len <= max_len);
    if (eq(arg, "-p") or eq(arg, "--patch") or eq(arg, "-u")) {
        o.diffs = .patch;
    } else if (eq(arg, "--stat")) {
        o.diffs = .stat;
    } else if (eq(arg, "--name-only")) {
        o.diffs = .name_only;
    } else if (eq(arg, "--name-status")) {
        o.diffs = .name_status;
    } else if (eq(arg, "-s") or eq(arg, "--no-patch") or eq(arg, "--quiet")) {
        o.diffs = .none;
    } else return false;
    return true;
}

/// `git log [OPTIONS] [REVISIONS] [-- PATHS]`.
pub fn log(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var o: Options = .{};
    if (try parseArgs(c, args, &o)) |code| return code;
    var r = (try c.need()) orelse return 128;
    var include: std.ArrayList(Oid) = .empty;
    var exclude: std.ArrayList(Oid) = .empty;
    for (o.revs.items) |name| {
        if (std.mem.find(u8, name, "..")) |_| {
            const range = (try revs.pair(&r, &.{name})) orelse return unknown(c, name);
            try exclude.append(c.a, range[0]);
            try include.append(c.a, range[1]);
        } else if (name[0] == '^') {
            try exclude.append(
                c.a,
                (try revs.resolve(&r, name[1..])) orelse return unknown(c, name),
            );
        } else if (try revs.resolve(&r, name)) |oid| {
            try include.append(c.a, oid);
        } else try o.paths.append(c.a, name);
    }
    if (include.items.len == 0) {
        const head = r.head() orelse {
            const ref = r.headRef() orelse "HEAD";
            return c.fatal(
                "your current branch '{s}' does not have any commits yet",
                .{changes.shortRef(ref)},
            );
        };
        try include.append(c.a, head);
    }
    const spec = try work.pathspec(&r, o.paths.items);
    var picked: std.ArrayList(Oid) = .empty;
    for (try revs.walk(&r, include.items, exclude.items)) |oid| {
        if (o.max) |m| if (picked.items.len >= m) break;
        if (!spec.all() and !try touches(&r, oid, spec)) continue;
        try picked.append(c.a, oid);
    }
    if (o.reverse) std.mem.reverse(Oid, picked.items);
    var out: std.ArrayList(u8) = .empty;
    for (picked.items, 0..) |oid, k| {
        const full = o.pretty == .medium or o.pretty == .full or o.pretty == .short;
        if (k > 0 and (o.separator or full)) try out.append(c.a, '\n');
        try entry(&r, &out, &o, oid);
    }
    try c.write(out.items);
    return 0;
}

fn unknown(c: *Ctx, name: Bytes) u8 {
    assert(name.len <= max_len);
    assert(c.cwd.len > 0);
    return c.fatal(
        "ambiguous argument '{s}': unknown revision or path not in the working tree.",
        .{name},
    );
}

/// Whether a commit changes a path the pathspec names, against its first parent.
fn touches(r: *const Repo, oid: Oid, spec: work.Pathspec) Error!bool {
    assert(r.git_dir.len > 0);
    assert(!spec.all());
    const pairs = try parentPairs(r, oid);
    for (pairs) |p| if (try spec.matches(r.a, p.path)) return true;
    return false;
}

fn parentPairs(r: *const Repo, oid: Oid) Error![]patch.Pair {
    assert(r.git_dir.len > 0);
    const commit = try r.commit(oid);
    const old = if (commit.parents.len > 0) try work.treeItems(r, commit.parents[0]) else &.{};
    const new = try work.flatten(r, commit.tree);
    assert(new.len <= max_len);
    return patch.compare(r.a, old, new);
}

/// One commit in the chosen format, with its diff when asked.
fn entry(r: *const Repo, out: *std.ArrayList(u8), o: *const Options, oid: Oid) Error!void {
    assert(r.git_dir.len > 0);
    assert(r.git_dir[0] == '/');
    const c = try r.commit(oid);
    const a = r.a;
    const name = if (o.abbrev) try revs.abbrev(r, oid) else &object.hex(oid);
    switch (o.pretty) {
        .oneline => try out.print(a, "{s} {s}\n", .{ name, subject(a, c.message) }),
        .raw_format => |fmt| {
            try format(r, out, o, oid, c, fmt);
            // An empty format with a diff prints the diff alone, as `--format=` does.
            if (!o.separator and (fmt.len > 0 or o.diffs == .none)) try out.append(a, '\n');
        },
        .medium, .full, .short => try header(r, out, o, name, c),
    }
    if (o.diffs == .none) return;
    const pairs = try parentPairs(r, oid);
    const sep_needed = switch (o.pretty) {
        .raw_format => |fmt| fmt.len > 0,
        .oneline => false,
        else => true,
    };
    if (sep_needed and o.diffs == .patch) try out.append(a, '\n');
    if (sep_needed and o.diffs != .patch and o.pretty != .raw_format) try out.append(a, '\n');
    try diffs(r, out, o.diffs, pairs);
}

fn diffs(
    r: *const Repo,
    out: *std.ArrayList(u8),
    kind: Diffs,
    pairs: []const patch.Pair,
) Error!void {
    assert(pairs.len <= max_len);
    assert(r.git_dir.len > 0);
    const sources: [2]patch.Source = .{ .objects, .objects };
    switch (kind) {
        .none => {},
        .patch => for (pairs) |p| try patch.patch(r, out, p, sources, 3),
        .stat => try patch.stat(r, out, pairs, sources),
        .name_only => for (pairs) |p| try out.print(r.a, "{s}\n", .{p.path}),
        .name_status => for (pairs) |p| {
            const k: u8 = if (p.old == null) 'A' else if (p.new == null) 'D' else 'M';
            try out.print(r.a, "{c}\t{s}\n", .{ k, p.path });
        },
    }
}

fn header(
    r: *const Repo,
    out: *std.ArrayList(u8),
    o: *const Options,
    name: Bytes,
    c: object.Commit,
) Error!void {
    assert(name.len > 0);
    assert(r.git_dir.len > 0);
    const a = r.a;
    try out.print(a, "commit {s}\n", .{name});
    if (c.parents.len > 1) {
        try out.appendSlice(a, "Merge:");
        for (c.parents) |p| try out.print(a, " {s}", .{object.hex(p)[0..7]});
        try out.append(a, '\n');
    }
    try out.print(a, "Author: {s} <{s}>\n", .{ c.author.name, c.author.email });
    if (o.pretty == .medium) try out.print(a, "Date:   {s}\n", .{try date(a, c.author, o.date)});
    if (o.pretty == .full) try out.print(
        a,
        "Commit: {s} <{s}>\n",
        .{ c.committer.name, c.committer.email },
    );
    try out.append(a, '\n');
    const message = if (o.pretty == .short) subject(a, c.message) else std.mem.trimEnd(
        u8,
        c.message,
        "\n",
    );
    var it = std.mem.splitScalar(u8, message, '\n');
    while (it.next()) |line| {
        if (line.len == 0) try out.append(a, '\n') else try out.print(a, "    {s}\n", .{line});
    }
}

/// The first paragraph of a message on one line.
pub fn subject(a: Allocator, message: Bytes) Bytes {
    assert(message.len <= max_len);
    const trimmed = std.mem.trimStart(u8, message, "\n");
    assert(trimmed.len <= message.len);
    const end = std.mem.find(u8, trimmed, "\n\n") orelse trimmed.len;
    const para = std.mem.trimEnd(u8, trimmed[0..end], "\n");
    if (std.mem.findScalar(u8, para, '\n') == null) return para;
    return std.mem.replaceOwned(u8, a, para, "\n", " ") catch para;
}

fn body(message: Bytes) Bytes {
    assert(message.len <= max_len);
    const trimmed = std.mem.trimStart(u8, message, "\n");
    assert(trimmed.len <= message.len);
    const end = std.mem.find(u8, trimmed, "\n\n") orelse return "";
    return std.mem.trimStart(u8, trimmed[end + 2 ..], "\n");
}

const weekdays = [_]Bytes{ "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" };
const months = [_]Bytes{
    "Jan", "Feb", "Mar", "Apr", "May", "Jun",
    "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
};

/// A signature's time in its own zone, in one of git's date styles (date.c `show_date`).
fn date(a: Allocator, s: object.Sign, style: DateStyle) Error!Bytes {
    assert(s.name.len <= max_len);
    const t = clock.civil(s.time + @as(i64, s.offset) * 60);
    const sign: u8 = if (s.offset < 0) '-' else '+';
    const abs: u32 = @abs(s.offset);
    const zone = try a.print("{c}{d:0>2}{d:0>2}", .{ sign, abs / 60, abs % 60 });
    assert(t.month >= 1);
    return switch (style) {
        .short => a.print("{d}-{d:0>2}-{d:0>2}", .{ t.year, t.month, t.day }),
        .iso => a.print(
            "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2} {s}",
            .{ t.year, t.month, t.day, t.hour, t.minute, t.second, zone },
        ),
        .iso_strict => a.print(
            "{d}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}{c}{d:0>2}:{d:0>2}",
            .{ t.year, t.month, t.day, t.hour, t.minute, t.second, sign, abs / 60, abs % 60 },
        ),
        .unix => a.print("{d}", .{s.time}),
        .raw => a.print("{d} {s}", .{ s.time, zone }),
        .rfc => a.print(
            "{s}, {d} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} {s}",
            .{
                weekdays[t.weekday],
                t.day,
                months[t.month - 1],
                t.year,
                t.hour,
                t.minute,
                t.second,
                zone,
            },
        ),
        .default => a.print(
            "{s} {s} {d} {d:0>2}:{d:0>2}:{d:0>2} {d} {s}",
            .{
                weekdays[t.weekday],
                months[t.month - 1],
                t.day,
                t.hour,
                t.minute,
                t.second,
                t.year,
                zone,
            },
        ),
    };
}

/// Expands the placeholders of a custom format (pretty.c `format_commit_one`).
fn format(
    r: *const Repo,
    out: *std.ArrayList(u8),
    o: *const Options,
    oid: Oid,
    c: object.Commit,
    fmt: Bytes,
) Error!void {
    assert(fmt.len <= max_len);
    assert(r.git_dir.len > 0);
    const a = r.a;
    var i: u32 = 0;
    while (i < fmt.len) {
        if (fmt[i] != '%' or i + 1 >= fmt.len) {
            try out.append(a, fmt[i]);
            i += 1;
            continue;
        }
        i += 1;
        const used = try placeholder(r, out, o, oid, c, fmt[i..]);
        if (used == 0) {
            try out.append(a, '%');
            continue;
        }
        i += used;
    }
    assert(i >= fmt.len);
}

fn placeholder(
    r: *const Repo,
    out: *std.ArrayList(u8),
    o: *const Options,
    oid: Oid,
    c: object.Commit,
    rest: Bytes,
) Error!u32 {
    assert(rest.len > 0);
    const a = r.a;
    switch (rest[0]) {
        'H' => try out.appendSlice(a, &object.hex(oid)),
        'h' => try out.appendSlice(a, try revs.abbrev(r, oid)),
        'T' => try out.appendSlice(a, &object.hex(c.tree)),
        't' => try out.appendSlice(a, object.hex(c.tree)[0..7]),
        'P', 'p' => for (c.parents, 0..) |p, k| {
            if (k > 0) try out.append(a, ' ');
            try out.appendSlice(a, if (rest[0] == 'P') &object.hex(p) else try revs.abbrev(r, p));
        },
        's' => try out.appendSlice(a, subject(a, c.message)),
        'b' => try out.appendSlice(a, body(c.message)),
        'B' => try out.appendSlice(a, c.message),
        'n' => try out.append(a, '\n'),
        '%' => try out.append(a, '%'),
        'a', 'c' => {
            if (rest.len < 2) return 0;
            return person(a, out, o, if (rest[0] == 'a') c.author else c.committer, rest[1]);
        },
        'd', 'D' => try decorations(r, out, oid, rest[0] == 'd'),
        'x' => {
            if (rest.len < 3) return 0;
            const byte = std.fmt.parseInt(u8, rest[1..3], 16) catch return 0;
            try out.append(a, byte);
            return 3;
        },
        else => return 0,
    }
    assert(out.items.len <= max_len);
    return 1;
}

fn person(
    a: Allocator,
    out: *std.ArrayList(u8),
    o: *const Options,
    s: object.Sign,
    key: u8,
) Error!u32 {
    assert(s.email.len <= max_len);
    assert(out.items.len <= max_len);
    switch (key) {
        'n' => try out.appendSlice(a, s.name),
        'e' => try out.appendSlice(a, s.email),
        'd' => try out.appendSlice(a, try date(a, s, o.date)),
        'D' => try out.appendSlice(a, try date(a, s, .rfc)),
        'i' => try out.appendSlice(a, try date(a, s, .iso)),
        'I' => try out.appendSlice(a, try date(a, s, .iso_strict)),
        't' => try out.appendSlice(a, try date(a, s, .unix)),
        's' => try out.appendSlice(a, try date(a, s, .short)),
        else => return 0,
    }
    return 2;
}

/// ` (HEAD -> main, origin/main)`: the refs that point at a commit.
fn decorations(r: *const Repo, out: *std.ArrayList(u8), oid: Oid, parens: bool) Error!void {
    assert(r.git_dir.len > 0);
    var names: std.ArrayList(Bytes) = .empty;
    const head_ref = r.headRef();
    const head = r.head();
    for ([_]Bytes{ "refs/heads", "refs/remotes", "refs/tags" }) |dir| {
        for (try r.sh.listDir(r.a, try r.path(dir))) |name| {
            const ref = try r.a.print("{s}/{s}", .{ dir, name });
            const target = r.resolveRef(ref) orelse continue;
            if (!std.mem.eql(u8, &target, &oid)) continue;
            const short = changes.shortRef(ref);
            if (head_ref != null and std.mem.eql(u8, head_ref.?, ref)) {
                try names.insert(r.a, 0, try r.a.print("HEAD -> {s}", .{short}));
            } else try names.append(r.a, short);
        }
    }
    if (head_ref == null and head != null and std.mem.eql(
        u8,
        &head.?,
        &oid,
    )) try names.insert(r.a, 0, "HEAD");
    if (names.items.len == 0) return;
    assert(names.items.len != 0);
    if (parens) try out.appendSlice(r.a, " (");
    for (names.items, 0..) |n, k| {
        if (k > 0) try out.appendSlice(r.a, ", ");
        try out.appendSlice(r.a, n);
    }
    if (parens) try out.append(r.a, ')');
}

/// `git show [OPTIONS] [OBJECT...]`: a commit with its patch, or a blob as `REV:path`.
pub fn show(c: *Ctx, args: []const Bytes) Error!u8 {
    assert(args.len <= max_len);
    assert(args.len > 0);
    var o: Options = .{ .diffs = .patch };
    if (try parseArgs(c, args, &o)) |code| return code;
    var r = (try c.need()) orelse return 128;
    if (o.revs.items.len == 0) try o.revs.append(c.a, "HEAD");
    var out: std.ArrayList(u8) = .empty;
    for (o.revs.items, 0..) |name, k| {
        if (std.mem.findScalar(u8, name, ':')) |colon| {
            if (try blobAt(c, &r, name[0..colon], name[colon + 1 ..])) |data| {
                try out.appendSlice(c.a, data);
                continue;
            }
            try c.write(out.items);
            return 128;
        }
        const oid = (try revs.resolve(&r, name)) orelse {
            try c.write(out.items);
            return unknown(c, name);
        };
        if (k > 0) try out.append(c.a, '\n');
        try entry(&r, &out, &o, oid);
    }
    try c.write(out.items);
    return 0;
}

/// The blob at `path` in a revision's tree, or git's error for a missing one.
fn blobAt(c: *Ctx, r: *const Repo, rev: Bytes, path: Bytes) Error!?Bytes {
    assert(rev.len <= max_len);
    assert(path.len <= max_len);
    const name = if (rev.len == 0) "HEAD" else rev;
    const oid = (try revs.resolve(r, name)) orelse {
        _ = c.fatal("invalid object name '{s}'.", .{name});
        return null;
    };
    const full = if (std.mem.startsWith(u8, path, "./")) try work.topRelative(r, path) else path;
    for (try work.treeItems(r, oid)) |item| {
        if (std.mem.eql(u8, item.path, full)) return try r.read(item.oid, .blob);
    }
    _ = c.fatal("path '{s}' does not exist in '{s}'", .{ full, name });
    return null;
}
