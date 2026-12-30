//! The `diff` command, as GNU diffutils 3.10 behaves: the normal, unified and context
//! formats, brief reports, whitespace and case options, and directory comparison. GNU
//! diffutils manual, "Invoking diff".
//!
//! Lines compare by Myers's O(ND) algorithm ("An O(ND) Difference Algorithm and Its
//! Variations", 1986), which keeps each step's furthest reaching paths. Runs of changes
//! then slide toward the end of the file while the lines allow it, as GNU's
//! `shift_boundaries` does, so `a b` against `a b b` adds the last line. The volume keeps
//! no times, so headers without `--label` carry the epoch.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const interp = @import("interp.zig");
const regex = @import("regex.zig");
const glob = @import("glob.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

/// The most lines either file holds.
const max_lines = 1 << 20;
/// The most cells the search keeps across its steps, about 256 MiB of `i32`.
const max_trace = 1 << 26;

const Format = enum { normal, unified, context, side };

const Options = struct {
    format: Format = .normal,
    context: u32 = 3,
    brief: bool = false,
    same: bool = false,
    new_file: bool = false,
    recursive: bool = false,
    all_space: bool = false,
    space_change: bool = false,
    fold: bool = false,
    blank: bool = false,
    strip_cr: bool = false,
    text: bool = false,
    ignore: ?regex.Regex = null,
    /// The lines that name a hunk's function, from -p or -F.
    func: ?regex.Regex = null,
    /// How many bytes of the function's line a hunk header keeps.
    func_width: u32 = 40,
    width: u32 = 130,
    suppress_common: bool = false,
    left_column: bool = false,
    /// `--color=always`, which wraps each line in GNU diff's default SGR codes.
    color: bool = false,
    labels: [2]?Bytes = .{ null, null },
    label_count: u32 = 0,
    excludes: std.ArrayList(glob.Pattern) = .empty,
    /// The options as written, which a directory comparison repeats before each pair.
    written: std.ArrayList(Bytes) = .empty,
    files: std.ArrayList(Bytes) = .empty,
};

/// The lines of one file, and whether its last line ends without a newline.
const Text = struct { lines: []const Bytes, keys: []const Bytes, bare_end: bool };

const Diff = struct {
    sh: *Shell,
    a: Allocator,
    o: *const Options,
    out: std.ArrayList(u8) = .empty,
    status: u8 = 0,
};

fn eql(x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.eql(u8, x, y);
}

fn fail(sh: *Shell, comptime fmt: []const u8, args: anytype) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    const text = sh.alloc().print("diff: " ++ fmt ++ "\n", args) catch return 2;
    sh.write(2, text) catch {};
    assert(text.len > 6);
    return 2;
}

fn usage(sh: *Shell, comptime fmt: []const u8, args: anytype) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    _ = fail(sh, fmt, args);
    sh.write(2, "diff: Try 'diff --help' for more information.\n") catch {};
    return 2;
}

const longs = std.StaticStringMap(u8).initComptime(.{
    .{ "brief", 'q' },                 .{ "report-identical-files", 's' },
    .{ "new-file", 'N' },              .{ "recursive", 'r' },
    .{ "ignore-all-space", 'w' },      .{ "ignore-space-change", 'b' },
    .{ "ignore-case", 'i' },           .{ "ignore-blank-lines", 'B' },
    .{ "text", 'a' },                  .{ "strip-trailing-cr", 'R' },
    .{ "unified", 'u' },               .{ "context", 'c' },
    .{ "ignore-matching-lines", 'I' }, .{ "label", 'L' },
    .{ "exclude", 'x' },               .{ "color", 'K' },
    .{ "minimal", 'd' },               .{ "expand-tabs", 't' },
    .{ "side-by-side", 'y' },          .{ "width", 'W' },
    .{ "show-c-function", 'p' },       .{ "show-function-line", 'F' },
    .{ "suppress-common-lines", 'S' }, .{ "left-column", 'l' },
});

/// Reads the options and operands. Returns a status after an error.
fn parseArgs(sh: *Shell, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(argv.len > 0);
    const a = sh.alloc();
    var k: u32 = 1;
    var done = false;
    while (k < argv.len) : (k += 1) {
        const arg = argv[k];
        if (done or arg.len < 2 or arg[0] != '-') {
            try o.files.append(a, arg);
            assert(o.files.items.len > 0);
            continue;
        }
        if (eql(arg, "--")) {
            done = true;
            continue;
        }
        try o.written.append(a, arg);
        if (arg[1] == '-') {
            if (try long(sh, o, argv, &k)) |status| return status;
            continue;
        }
        var i: u32 = 1;
        while (i < arg.len) : (i += 1) {
            const c = arg[i];
            if (std.mem.findScalar(u8, "UCIxLWF", c) != null) {
                const value = if (i + 1 < arg.len) arg[i + 1 ..] else blk: {
                    k += 1;
                    const missing = "option requires an argument -- '{c}'";
                    if (k >= argv.len) return usage(sh, missing, .{c});
                    try o.written.append(a, argv[k]);
                    break :blk argv[k];
                };
                if (try option(sh, o, c, value)) |status| return status;
                break;
            }
            if (try option(sh, o, c, null)) |status| return status;
        }
    }
    assert(k >= argv.len);
    return null;
}

fn long(sh: *Shell, o: *Options, argv: []const Bytes, k: *u32) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    const arg = argv[k.*];
    const eq = std.mem.findScalar(u8, arg, '=');
    const name = arg[2 .. eq orelse arg.len];
    assert(name.len <= arg.len);
    const c = longs.get(name) orelse return usage(sh, "unrecognized option '{s}'", .{arg});
    var value: ?Bytes = if (eq) |e| arg[e + 1 ..] else null;
    const needs = c == 'I' or c == 'L' or c == 'x' or c == 'W' or c == 'F';
    if (needs and value == null) {
        k.* += 1;
        if (k.* >= argv.len) return usage(sh, "option '{s}' requires an argument", .{arg});
        try o.written.append(sh.alloc(), argv[k.*]);
        value = argv[k.*];
    }
    if (c == 'u' or c == 'c') {
        if (value) |v| return option(sh, o, if (c == 'u') 'U' else 'C', v);
    }
    assert(c != 0);
    return option(sh, o, c, value);
}

fn option(sh: *Shell, o: *Options, c: u8, value: ?Bytes) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    switch (c) {
        'u' => o.format = .unified,
        'c' => o.format = .context,
        'U', 'C' => {
            o.format = if (c == 'U') .unified else .context;
            o.context = std.fmt.parseInt(u32, value.?, 10) catch
                return usage(sh, "invalid context length '{s}'", .{value.?});
        },
        'q' => o.brief = true,
        's' => o.same = true,
        'N' => o.new_file = true,
        'r' => o.recursive = true,
        'w' => o.all_space = true,
        'b' => o.space_change = true,
        'i' => o.fold = true,
        'B' => o.blank = true,
        'a' => o.text = true,
        'R' => o.strip_cr = true,
        'd', 't' => {},
        'K' => o.color = value != null and eql(value.?, "always"),
        'p', 'F' => {
            const src = if (c == 'p')
                "^[[:alpha:]$_]"
            else
                try regex.fromBasic(sh.alloc(), value.?);
            o.func = regex.compile(sh.alloc(), src, false) catch
                return fail(sh, "{s}: invalid regular expression", .{src});
        },
        'y' => o.format = .side,
        'S' => o.suppress_common = true,
        'l' => o.left_column = true,
        'W' => {
            const width = std.fmt.parseInt(u32, value.?, 10) catch 0;
            if (width == 0) return usage(sh, "invalid width '{s}'", .{value.?});
            o.width = @min(width, max_width);
        },
        'I' => {
            const src = try regex.fromBasic(sh.alloc(), value.?);
            o.ignore = regex.compile(sh.alloc(), src, false) catch
                return fail(sh, "{s}: invalid regular expression", .{value.?});
        },
        'L' => {
            if (o.label_count < 2) o.labels[o.label_count] = value.?;
            o.label_count += 1;
        },
        'x' => {
            const pattern = glob.compile(sh.alloc(), value.?, null, false) catch return 2;
            try o.excludes.append(sh.alloc(), pattern);
            assert(o.excludes.items.len > 0);
        },
        else => return usage(sh, "invalid option -- '{c}'", .{c}),
    }
    return null;
}

/// Splits a file into lines, and the keys they compare by under the options. A last line
/// without a newline gets its own key, since GNU diff counts it as different.
fn load(d: *Diff, data: Bytes) Error!?Text {
    assert(data.len <= max_len);
    var lines: std.ArrayList(Bytes) = .empty;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |raw| {
        if (it.peek() == null and raw.len == 0) break;
        if (lines.items.len >= max_lines) return error.Limit;
        assert(lines.items.len < max_lines);
        const line = if (d.o.strip_cr and raw.len > 0 and raw[raw.len - 1] == '\r')
            raw[0 .. raw.len - 1]
        else
            raw;
        try lines.append(d.a, line);
    }
    const bare_end = data.len > 0 and data[data.len - 1] != '\n';
    const keys = try d.a.alloc(Bytes, lines.items.len);
    for (lines.items, keys) |line, *key| key.* = try normalize(d, line);
    if (bare_end) keys[keys.len - 1] = try d.a.print("{s}\x00", .{keys[keys.len - 1]});
    assert(keys.len == lines.items.len);
    return .{ .lines = lines.items, .keys = keys, .bare_end = bare_end };
}

fn normalize(d: *Diff, line: Bytes) Error!Bytes {
    assert(line.len <= max_len);
    const o = d.o;
    if (!o.all_space and !o.space_change and !o.fold) return line;
    var key: std.ArrayList(u8) = .empty;
    var space = false;
    for (line) |c| {
        const blank = c == ' ' or c == '\t' or c == '\r' or c == 11 or c == 12;
        if (blank and o.all_space) continue;
        if (blank and o.space_change) {
            space = true;
            continue;
        }
        if (space and key.items.len > 0) try key.append(d.a, ' ');
        space = false;
        try key.append(d.a, if (o.fold) std.ascii.toLower(c) else c);
        assert(key.items.len > 0);
    }
    assert(key.items.len <= line.len);
    return key.items;
}

/// Marks the lines to delete from `x` and insert from `y` along a shortest edit script.
fn compare(d: *Diff, x: []const Bytes, y: []const Bytes, del: []bool, ins: []bool) Error!void {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    const n: i64 = @intCast(x.len);
    const m: i64 = @intCast(y.len);
    const max: i64 = n + m;
    const v = try d.a.alloc(i64, @intCast(2 * max + 3));
    @memset(v, 0);
    var trace: std.ArrayList([]i64) = .empty;
    var cells: u32 = 0;
    var found: ?i64 = null;
    var depth: i64 = 0;
    while (depth <= max and found == null) : (depth += 1) {
        const lo: u32 = @intCast(max - depth);
        const hi: u32 = @intCast(max + depth + 2);
        cells += hi - lo + 1;
        if (cells > max_trace) {
            @memset(del, true);
            @memset(ins, true);
            return;
        }
        try trace.append(d.a, try d.a.dupe(i64, v[lo .. hi + 1]));
        assert(trace.items.len > 0);
        var k: i64 = -depth;
        while (k <= depth) : (k += 2) {
            const at: u32 = @intCast(k + max + 1);
            const down = k == -depth or (k != depth and v[at - 1] < v[at + 1]);
            var px = if (down) v[at + 1] else v[at - 1] + 1;
            var py = px - k;
            while (px < n and py < m and eql(x[@intCast(px)], y[@intCast(py)])) {
                px += 1;
                py += 1;
            }
            v[at] = px;
            if (px >= n and py >= m) found = depth;
        }
    }
    try backtrack(trace.items, .{ .n = n, .m = m, .max = max, .last = found.? }, del, ins);
}

const Path = struct { n: i64, m: i64, max: i64, last: i64 };

fn backtrack(trace: []const []i64, path: Path, del: []bool, ins: []bool) Error!void {
    assert(trace.len <= max_len);
    assert(del.len <= max_len);
    const n = path.n;
    const m = path.m;
    const max = path.max;
    const last = path.last;
    var px = n;
    var py = m;
    var depth = last;
    while (depth >= 0) : (depth -= 1) {
        const row = trace[@intCast(depth)];
        const base = max - depth;
        const k = px - py;
        const cell = struct {
            fn at(r: []const i64, b: i64, mx: i64, kk: i64) i64 {
                assert(r.len <= max_len);
                return r[@intCast(kk + mx + 1 - b)];
            }
        }.at;
        const lower = cell(row, base, max, k - 1);
        const down = k == -depth or (k != depth and lower < cell(row, base, max, k + 1));
        const prev_k = if (down) k + 1 else k - 1;
        const prev_x = cell(row, base, max, prev_k);
        const prev_y = prev_x - prev_k;
        while (px > prev_x and py > prev_y) {
            px -= 1;
            py -= 1;
        }
        if (depth > 0) {
            if (down) ins[@intCast(prev_y)] = true else del[@intCast(prev_x)] = true;
        }
        px = prev_x;
        py = prev_y;
    }
    assert(px <= 0);
    assert(py <= 0);
}

/// Slides each run of changed lines toward the end while the line after it equals its
/// first line, which keeps the script valid and joins runs as GNU diff does.
fn shift(keys: []const Bytes, changed: []bool) void {
    assert(keys.len <= max_len);
    var i: u32 = 0;
    while (i < changed.len) {
        if (!changed[i]) {
            i += 1;
            continue;
        }
        var start = i;
        var end = i;
        while (end < changed.len and changed[end]) end += 1;
        assert(end <= changed.len);
        while (end < changed.len and !changed[end] and eql(keys[start], keys[end])) {
            changed[start] = false;
            changed[end] = true;
            start += 1;
            end += 1;
            while (end < changed.len and changed[end]) end += 1;
        }
        i = end;
    }
    assert(i == changed.len);
}

/// One change: lines `a0..a1` of the first file become lines `b0..b1` of the second.
const Change = struct { a0: u32, a1: u32, b0: u32, b1: u32 };

fn changes(d: *Diff, x: Text, y: Text) Error![]const Change {
    assert(x.lines.len <= max_lines);
    const del = try d.a.alloc(bool, x.keys.len);
    const ins = try d.a.alloc(bool, y.keys.len);
    @memset(del, false);
    @memset(ins, false);
    try compare(d, x.keys, y.keys, del, ins);
    shift(x.keys, del);
    shift(y.keys, ins);
    var list: std.ArrayList(Change) = .empty;
    var i: u32 = 0;
    var j: u32 = 0;
    while (i < del.len or j < ins.len) {
        if (i < del.len and j < ins.len and !del[i] and !ins[j]) {
            i += 1;
            j += 1;
            continue;
        }
        const c0 = i;
        const d0 = j;
        while (i < del.len and del[i]) i += 1;
        while (j < ins.len and ins[j]) j += 1;
        if (c0 == i and d0 == j) break;
        const c: Change = .{ .a0 = c0, .a1 = i, .b0 = d0, .b1 = j };
        if (!try ignored(d, x, y, c)) try list.append(d.a, c);
    }
    assert(i <= del.len);
    assert(j <= ins.len);
    return list.items;
}

/// Whether -B or -I drops a change: every line it touches is blank, or matches.
fn ignored(d: *Diff, x: Text, y: Text, c: Change) Error!bool {
    assert(x.lines.len <= max_lines);
    assert(y.lines.len <= max_lines);
    if (!d.o.blank and d.o.ignore == null) return false;
    for ([2][]const Bytes{ x.lines[c.a0..c.a1], y.lines[c.b0..c.b1] }) |part| {
        for (part) |line| {
            const blank = d.o.blank and std.mem.trim(u8, line, " \t\r").len == 0;
            const match = if (d.o.ignore) |re| (try regex.search(d.a, re, line)) != null else false;
            if (!blank and !match) return false;
        }
    }
    return true;
}

fn emitLine(d: *Diff, prefix: Bytes, t: Text, k: u32) Error!void {
    assert(prefix.len <= max_len);
    assert(t.lines.len <= max_lines);
    try d.out.appendSlice(d.a, prefix);
    try d.out.appendSlice(d.a, t.lines[k]);
    try d.out.append(d.a, '\n');
    if (t.bare_end and k + 1 == t.lines.len)
        try d.out.appendSlice(d.a, "\\ No newline at end of file\n");
}

fn range(d: *Diff, lo: u32, hi: u32) Error!void {
    assert(d.out.items.len <= max_len);
    assert(d.status <= 2);
    if (hi - lo == 1) return d.out.print(d.a, "{d}", .{hi});
    if (hi == lo) return d.out.print(d.a, "{d}", .{lo});
    try d.out.print(d.a, "{d},{d}", .{ lo + 1, hi });
}

fn normal(d: *Diff, x: Text, y: Text, list: []const Change) Error!void {
    assert(x.lines.len <= max_lines);
    assert(y.lines.len <= max_lines);
    for (list) |c| {
        const kind: u8 = if (c.a0 == c.a1) 'a' else if (c.b0 == c.b1) 'd' else 'c';
        try range(d, c.a0, c.a1);
        try d.out.append(d.a, kind);
        try range(d, c.b0, c.b1);
        try d.out.append(d.a, '\n');
        for (c.a0..c.a1) |k| try emitLine(d, "< ", x, @intCast(k));
        if (kind == 'c') try d.out.appendSlice(d.a, "---\n");
        for (c.b0..c.b1) |k| try emitLine(d, "> ", y, @intCast(k));
    }
}

/// The changes that share a hunk: those whose gap is at most twice the context.
fn hunkEnd(list: []const Change, from: u32, lines: u32) u32 {
    assert(list.len <= max_len);
    assert(from < list.len);
    var end = from + 1;
    while (end < list.len and list[end].a0 - list[end - 1].a1 <= 2 *| lines) end += 1;
    return end;
}

/// Appends the last line before `at` that names a function, cut to the option's width.
/// git trims the blanks that end the cut line, and GNU keeps them.
fn function(d: *Diff, x: Text, at: u32) Error!void {
    assert(d.out.items.len <= max_len);
    assert(x.lines.len <= max_lines);
    const re = d.o.func orelse return;
    var k = at;
    while (k > 0) {
        k -= 1;
        if ((try regex.search(d.a, re, x.lines[k])) == null) continue;
        const name = x.lines[k][0..@min(d.o.func_width, x.lines[k].len)];
        try d.out.append(d.a, ' ');
        try d.out.appendSlice(d.a, if (d.o.func_width == 40) name else std.mem.trimEnd(
            u8,
            name,
            " \t\r",
        ));
        return;
    }
}

fn unifiedRange(d: *Diff, lo: u32, hi: u32) Error!void {
    assert(d.out.items.len <= max_len);
    assert(d.status <= 2);
    if (hi - lo == 1) return d.out.print(d.a, "{d}", .{hi});
    if (hi == lo) return d.out.print(d.a, "{d},0", .{lo});
    try d.out.print(d.a, "{d},{d}", .{ lo + 1, hi - lo });
}

fn unified(d: *Diff, x: Text, y: Text, list: []const Change) Error!void {
    assert(x.lines.len <= max_lines);
    assert(y.lines.len <= max_lines);
    const ctx = d.o.context;
    var h: u32 = 0;
    while (h < list.len) {
        const end = hunkEnd(list, h, ctx);
        const first = list[h];
        const last = list[end - 1];
        const a_lo = first.a0 -| ctx;
        const a_hi = @min(x.lines.len, last.a1 +| ctx);
        const b_lo = first.b0 - (first.a0 - a_lo);
        const b_hi = last.b1 + (a_hi - last.a1);
        try d.out.appendSlice(d.a, "@@ -");
        try unifiedRange(d, a_lo, a_hi);
        try d.out.appendSlice(d.a, " +");
        try unifiedRange(d, b_lo, b_hi);
        try d.out.appendSlice(d.a, " @@");
        try function(d, x, a_lo);
        try d.out.append(d.a, '\n');
        assert(d.out.items.len > 0);
        var pos = a_lo;
        for (list[h..end]) |c| {
            for (pos..c.a0) |k| try emitLine(d, " ", x, @intCast(k));
            for (c.a0..c.a1) |k| try emitLine(d, "-", x, @intCast(k));
            for (c.b0..c.b1) |k| try emitLine(d, "+", y, @intCast(k));
            pos = c.a1;
        }
        for (pos..a_hi) |k| try emitLine(d, " ", x, @intCast(k));
        h = end;
    }
}

fn context(d: *Diff, x: Text, y: Text, list: []const Change) Error!void {
    assert(x.lines.len <= max_lines);
    assert(y.lines.len <= max_lines);
    const ctx = d.o.context;
    var h: u32 = 0;
    while (h < list.len) {
        const end = hunkEnd(list, h, ctx);
        const group = list[h..end];
        assert(group.len <= list.len);
        const a_lo = group[0].a0 -| ctx;
        const a_hi = @min(x.lines.len, group[group.len - 1].a1 +| ctx);
        const b_lo = group[0].b0 - (group[0].a0 - a_lo);
        const b_hi = group[group.len - 1].b1 + (a_hi - group[group.len - 1].a1);
        try d.out.appendSlice(d.a, "***************");
        try function(d, x, a_lo);
        try d.out.appendSlice(d.a, "\n*** ");
        try range(d, a_lo, a_hi);
        try d.out.appendSlice(d.a, " ****\n");
        try contextSide(d, x, group, a_lo, a_hi, true);
        try d.out.appendSlice(d.a, "--- ");
        try range(d, b_lo, b_hi);
        try d.out.appendSlice(d.a, " ----\n");
        try contextSide(d, y, group, b_lo, b_hi, false);
        h = end;
    }
}

/// One side of a context hunk, printed only when the side has changed lines.
fn contextSide(
    d: *Diff,
    t: Text,
    group: []const Change,
    lo: u32,
    hi: u32,
    first: bool,
) Error!void {
    assert(t.lines.len <= max_lines);
    assert(group.len <= max_len);
    var any = false;
    for (group) |c| any = any or (if (first) c.a1 > c.a0 else c.b1 > c.b0);
    if (!any) return;
    var pos = lo;
    for (group) |c| {
        const s = if (first) c.a0 else c.b0;
        const e = if (first) c.a1 else c.b1;
        const both = c.a1 > c.a0 and c.b1 > c.b0;
        for (pos..s) |k| try emitLine(d, "  ", t, @intCast(k));
        const mark = if (both) "! " else if (first) "- " else "+ ";
        for (s..e) |k| try emitLine(d, mark, t, @intCast(k));
        pos = e;
    }
    for (pos..hi) |k| try emitLine(d, "  ", t, @intCast(k));
}

fn header(d: *Diff, names: [2]Bytes) Error!void {
    assert(d.out.items.len <= max_len);
    assert(d.status <= 2);
    const marks: [2]Bytes = if (d.o.format == .unified) .{ "---", "+++" } else .{ "***", "---" };
    for (names, 0..) |name, k| {
        if (d.o.labels[k]) |label| {
            try d.out.print(d.a, "{s} {s}\n", .{ marks[k], label });
        } else {
            // The header shows each file's modification time, as GNU diff prints it.
            const st = if (std.mem.eql(u8, name, "-")) null else d.sh.stat(d.a, name);
            const ns: i64 = if (st) |r| r.meta.mtime else 0;
            const when = try @import("meta.zig").fullTime(d.a, ns);
            try d.out.print(d.a, "{s} {s}\t{s}\n", .{ marks[k], name, when });
        }
    }
}

fn identical(d: *Diff, names: [2]Bytes) Error!void {
    assert(d.out.items.len <= max_len);
    assert(d.status <= 2);
    try d.out.print(d.a, "Files {s} and {s} are identical\n", .{ names[0], names[1] });
}

fn binary(data: Bytes) bool {
    assert(data.len <= max_len);
    return std.mem.findScalar(u8, data[0..@min(data.len, 32768)], 0) != null;
}

/// Compares two files' contents and writes their differences. Returns whether they differ.
fn files(d: *Diff, names: [2]Bytes, data: [2]Bytes, prefix: ?Bytes) Error!bool {
    assert(d.out.items.len <= max_len);
    assert(d.status <= 2);
    if (eql(data[0], data[1])) {
        if (d.o.same) try identical(d, names);
        return false;
    }
    if (!d.o.text and (binary(data[0]) or binary(data[1]))) {
        const what = if (d.o.brief) "Files" else "Binary files";
        try d.out.print(d.a, "{s} {s} and {s} differ\n", .{ what, names[0], names[1] });
        return true;
    }
    const x = (try load(d, data[0])).?;
    const y = (try load(d, data[1])).?;
    const list = try changes(d, x, y);
    if (list.len == 0) {
        if (d.o.same) try identical(d, names);
        return false;
    }
    if (d.o.brief) {
        try d.out.print(d.a, "Files {s} and {s} differ\n", .{ names[0], names[1] });
        return true;
    }
    if (prefix) |p| try d.out.print(d.a, "{s}{s} {s}\n", .{ p, names[0], names[1] });
    switch (d.o.format) {
        .normal => try normal(d, x, y, list),
        .unified => {
            try header(d, names);
            try unified(d, x, y, list);
        },
        .context => {
            try header(d, names);
            try context(d, x, y, list);
        },
        .side => try side(d, x, y, list),
    }
    return true;
}

/// Runs `diff`. Returns 0 when the inputs match, 1 when they differ, 2 on trouble.
pub fn diff(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    const a = sh.alloc();
    var o: Options = .{};
    if (try parseArgs(sh, argv, &o)) |status| return status;
    const operands = o.files.items;
    if (operands.len < 2) {
        if (operands.len == 0) return usage(sh, "missing operand after 'diff'", .{});
        return usage(sh, "missing operand after '{s}'", .{operands[0]});
    }
    if (operands.len > 2) return usage(sh, "extra operand '{s}'", .{operands[2]});
    var d: Diff = .{ .sh = sh, .a = a, .o = &o };
    var names: [2]Bytes = .{ operands[0], operands[1] };
    var dirs: [2]bool = undefined;
    // No file has an empty name.
    for (names, 0..) |name, k| {
        dirs[k] = name.len > 0 and !eql(name, "-") and sh.isDir(a, name);
    }
    if (dirs[0] and dirs[1]) {
        const differ = try tree(&d, names);
        try sh.write(1, try painted(a, &o, d.out.items));
        return if (d.status == 2) 2 else @intFromBool(differ);
    }
    // A directory against a file compares the file of the same name inside it.
    for (0..2) |k| if (dirs[k]) {
        const other = names[1 - k];
        const slash = std.mem.findScalarLast(u8, other, '/');
        const base = if (slash) |s_| other[s_ + 1 ..] else other;
        names[k] = try a.print("{s}/{s}", .{ std.mem.trimEnd(u8, names[k], "/"), base });
    };
    var data: [2]Bytes = undefined;
    for (names, 0..) |name, k| {
        data[k] = (try read(&d, name, names[1 - k])) orelse return 2;
    }
    const differ = try files(&d, names, data, null);
    try sh.write(1, try painted(a, &o, d.out.items));
    return @intFromBool(differ);
}

/// The output with each line in GNU diff's default colors under `--color=always`: headers
/// bold, hunk lines cyan, removed lines red and added lines green.
fn painted(a: Allocator, o: *const Options, text: Bytes) Error!Bytes {
    assert(text.len <= max_len);
    if (!o.color or o.format == .side) return text;
    var out: std.ArrayList(u8) = .empty;
    var heading = o.format != .normal;
    var new_side = false;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (it.index == null and line.len == 0) break;
        const code: Bytes = blk: {
            if (line.len == 0) break :blk "";
            if (std.mem.eql(u8, line, "***************")) {
                heading = false;
                break :blk "";
            }
            if (heading and (std.mem.startsWith(u8, line, "--- ") or
                std.mem.startsWith(u8, line, "+++ ") or std.mem.startsWith(u8, line, "*** ")))
            {
                break :blk "1";
            }
            heading = false;
            break :blk switch (o.format) {
                .unified => lineCode(line[0], "@-+"),
                .context => if (line[0] == '*' or line[0] == '-') ctx: {
                    new_side = line[0] == '-';
                    break :ctx "36";
                } else if (new_side) "32" else "31",
                else => if (std.ascii.isDigit(line[0])) "36" else lineCode(line[0], "?<>"),
            };
        };
        if (code.len == 0) {
            try out.print(a, "{s}\n", .{line});
        } else try out.print(a, "\x1b[{s}m{s}\x1b[0m\n", .{ code, line });
    }
    return out.items;
}

/// The color of a line by its first byte: the hunk mark, the removed mark, the added mark.
fn lineCode(first: u8, marks: *const [3]u8) Bytes {
    assert(marks.len == 3);
    if (first == marks[0]) return "36";
    if (first == marks[1]) return "31";
    return if (first == marks[2]) "32" else "";
}

fn read(d: *Diff, name: Bytes, other: Bytes) Error!?Bytes {
    assert(name.len <= max_len);
    assert(other.len <= max_len);
    if (eql(name, "-")) return d.sh.takeInput();
    return d.sh.readPath(d.a, name) catch |e| {
        const there = other.len > 0 and d.sh.exists(d.a, other);
        if (e == error.NotFound and d.o.new_file and there) return "";
        return if (fail(d.sh, "{s}: No such file or directory", .{name}) == 2) null else null;
    };
}

/// One directory pair of a comparison, and the next name it reaches.
const Level = struct { left: Bytes, right: Bytes, names: []const Bytes, at: u32 = 0 };

fn excluded(d: *Diff, name: Bytes) Error!bool {
    assert(d.out.items.len <= max_len);
    assert(name.len <= max_len);
    for (d.o.excludes.items) |p| if (try glob.matches(d.a, p, name, false)) return true;
    return false;
}

/// The names in either directory, sorted, without excluded ones.
fn listNames(d: *Diff, left: Bytes, right: Bytes) Error![]const Bytes {
    assert(left.len <= max_len);
    assert(right.len <= max_len);
    var all: std.ArrayList(Bytes) = .empty;
    for ([2]Bytes{ left, right }) |dir| {
        for (try d.sh.listDir(d.a, dir)) |name| {
            if (try excluded(d, name)) continue;
            for (all.items) |seen| {
                if (eql(seen, name)) break;
            } else try all.append(d.a, name);
        }
    }
    std.mem.sort(Bytes, all.items, {}, struct {
        fn less(_: void, x: Bytes, y: Bytes) bool {
            assert(x.len <= max_len);
            assert(y.len <= max_len);
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return all.items;
}

/// The header before each pair of files in a directory comparison: `diff`, the options as
/// written, and the two paths.
fn command(d: *Diff) Error!Bytes {
    assert(d.out.items.len <= max_len);
    assert(d.status <= 2);
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(d.a, "diff ");
    for (d.o.written.items) |w| {
        try quote(d, &text, w);
        try text.append(d.a, ' ');
    }
    return text.items;
}

/// Quotes a word as GNU's quotearg does in its shell style: single quotes around a word with
/// any byte outside a safe set.
fn quote(d: *Diff, text: *std.ArrayList(u8), w: Bytes) Error!void {
    assert(d.out.items.len <= max_len);
    assert(w.len <= max_len);
    var safe = w.len > 0;
    for (w) |c| safe = safe and (std.ascii.isAlphanumeric(c) or
        std.mem.findScalar(u8, "%+,-./:@^_", c) != null);
    if (safe) return text.appendSlice(d.a, w);
    try text.append(d.a, '\'');
    for (w) |c| if (c == '\'') try text.appendSlice(d.a, "'\\''") else try text.append(d.a, c);
    try text.append(d.a, '\'');
}

/// Compares two directories, in sorted order, descending into common ones with -r.
fn tree(d: *Diff, top: [2]Bytes) Error!bool {
    assert(d.out.items.len <= max_len);
    assert(d.status <= 2);
    var stack: std.ArrayList(Level) = .empty;
    const first = try listNames(d, top[0], top[1]);
    try stack.append(d.a, .{ .left = top[0], .right = top[1], .names = first });
    assert(stack.items.len > 0);
    const prefix = try command(d);
    var differ = false;
    for (0..max_lines) |_| {
        const level = if (stack.items.len > 0) &stack.items[stack.items.len - 1] else return differ;
        if (level.at >= level.names.len) {
            _ = stack.pop();
            continue;
        }
        const name = level.names[level.at];
        level.at += 1;
        const l = try d.a.print("{s}/{s}", .{ std.mem.trimEnd(u8, level.left, "/"), name });
        const r = try d.a.print("{s}/{s}", .{ std.mem.trimEnd(u8, level.right, "/"), name });
        const in = [2]bool{ d.sh.exists(d.a, l), d.sh.exists(d.a, r) };
        const dir = [2]bool{ in[0] and d.sh.isDir(d.a, l), in[1] and d.sh.isDir(d.a, r) };
        if (in[0] and in[1] and dir[0] and dir[1]) {
            if (d.o.recursive) {
                try stack.append(d.a, .{ .left = l, .right = r, .names = try listNames(d, l, r) });
            } else try d.out.print(d.a, "Common subdirectories: {s} and {s}\n", .{ l, r });
            continue;
        }
        const parents = [2]Bytes{ level.left, level.right };
        differ = try entry(d, .{ l, r }, in, dir, parents, name, prefix) or differ;
    }
    return error.Limit;
}

fn entry(
    d: *Diff,
    paths: [2]Bytes,
    in: [2]bool,
    dir: [2]bool,
    parents: [2]Bytes,
    name: Bytes,
    prefix: Bytes,
) Error!bool {
    assert(name.len <= max_len);
    if (in[0] and in[1] and dir[0] != dir[1]) {
        const kinds = [2]Bytes{
            if (dir[0]) "directory" else "regular file",
            if (dir[1]) "directory" else "regular file",
        };
        try d.out.print(d.a, "File {s} is a {s} while file {s} is a {s}\n", .{
            paths[0], kinds[0], paths[1], kinds[1],
        });
        return true;
    }
    if (!in[0] or !in[1]) {
        const present: u32 = if (in[0]) 0 else 1;
        if (!d.o.new_file or dir[present]) {
            try d.out.print(d.a, "Only in {s}: {s}\n", .{ parents[present], name });
            return true;
        }
    }
    var data: [2]Bytes = undefined;
    for (paths, 0..) |p, k| data[k] = if (in[k]) d.sh.readPath(d.a, p) catch "" else "";
    assert(@as(u8, @intFromBool(in[0])) + @intFromBool(in[1]) > 0);
    return files(d, paths, data, prefix);
}

/// The columns of side-by-side output: half of each line's width, and where the right
/// column starts. GNU diff's `side.c`, with tabs every 8 columns.
const Columns = struct { half: u32, right: u32 };

/// The widest output, so sums of columns stay in 32 bits. No line reaches it.
const max_width = 1 << 30;

fn columns(width: u32) Columns {
    assert(width >= 1);
    assert(width <= max_width);
    const off = (width + 8 + 3) / 16 * 8;
    const half = @min(off -| 3, width -| off);
    assert(half <= width);
    return .{ .half = half, .right = if (half > 0) off else width };
}

/// Moves from column `from` to column `to` with tabs, then spaces.
fn tabTo(d: *Diff, from: u32, to: u32) Error!u32 {
    assert(d.out.items.len <= max_len);
    assert(d.status <= 2);
    var col = from;
    var tab = from + 8 - from % 8;
    while (tab <= to) : (tab += 8) {
        try d.out.append(d.a, '\t');
        col = tab;
    }
    while (col < to) : (col += 1) try d.out.append(d.a, ' ');
    return to;
}

/// Writes up to `bound` columns of a line starting at column `indent`. Returns the column
/// it reached.
fn halfLine(d: *Diff, text: Bytes, indent: u32, bound: u32) Error!u32 {
    assert(text.len <= max_len);
    var in_pos = indent;
    var out_pos = indent;
    const limit = indent + bound;
    for (text) |c| {
        if (c == '\t') {
            const stop = out_pos + 8 - in_pos % 8;
            if (in_pos == out_pos and stop < limit) {
                out_pos = stop;
                try d.out.append(d.a, c);
                assert(d.out.items.len > 0);
            }
            in_pos += 8 - in_pos % 8;
            continue;
        }
        if (in_pos < limit) {
            in_pos += 1;
            out_pos = in_pos;
            try d.out.append(d.a, c);
        } else in_pos += 1;
    }
    assert(out_pos <= limit);
    return out_pos;
}

fn sideLine(d: *Diff, left: ?Bytes, sep: u8, right: ?Bytes) Error!void {
    assert(d.out.items.len <= max_len);
    assert(d.status <= 2);
    const cols = columns(d.o.width);
    var col: u32 = 0;
    if (left) |l| col = try halfLine(d, l, 0, cols.half);
    if (sep != ' ') {
        col = try tabTo(d, col, (cols.half + cols.right - 1) / 2) + 1;
        try d.out.append(d.a, sep);
    }
    if (right) |r| if (r.len > 0) {
        col = try tabTo(d, col, cols.right);
        _ = try halfLine(d, r, col, cols.half);
    };
    try d.out.append(d.a, '\n');
}

fn side(d: *Diff, x: Text, y: Text, list: []const Change) Error!void {
    assert(x.lines.len <= max_lines);
    var i: u32 = 0;
    var j: u32 = 0;
    for (0..list.len + 1) |n| {
        const next: Change = if (n < list.len) list[n] else .{
            .a0 = @intCast(x.lines.len),
            .a1 = @intCast(x.lines.len),
            .b0 = @intCast(y.lines.len),
            .b1 = @intCast(y.lines.len),
        };
        while (i < next.a0) : ({
            i += 1;
            j += 1;
        }) {
            if (d.o.suppress_common) continue;
            if (d.o.left_column) {
                try sideLine(d, x.lines[i], '(', null);
            } else try sideLine(d, x.lines[i], ' ', y.lines[j]);
        }
        const pairs = @min(next.a1 - next.a0, next.b1 - next.b0);
        for (0..pairs) |k| try sideLine(d, x.lines[next.a0 + k], '|', y.lines[next.b0 + k]);
        for (next.a0 + pairs..next.a1) |k| try sideLine(d, x.lines[k], '<', null);
        for (next.b0 + pairs..next.b1) |k| try sideLine(d, null, '>', y.lines[k]);
        i = next.a1;
        j = next.b1;
    }
    assert(i == x.lines.len);
}

/// The hunks of a git diff: the text from the first `@@` line, and the lines each side
/// lost and gained.
pub const Hunks = struct { text: Bytes, added: u32, removed: u32 };

/// Compares two texts line by line as `git diff` prints them: three lines of context, and
/// a hunk's function from the last line before it that starts with a letter, `_` or `$`
/// (`def_ff` in git's xdiff/xemit.c, cut to 80 bytes).
pub fn hunks(sh: *Shell, a: Allocator, old: Bytes, new: Bytes, lines: u32) Error!Hunks {
    assert(old.len <= max_len);
    assert(new.len <= max_len);
    const o: Options = .{
        .format = .unified,
        .func = try regex.compile(a, "^[[:alpha:]$_]", false),
        .func_width = 80,
        .context = lines,
    };
    var d: Diff = .{ .sh = sh, .a = a, .o = &o };
    const x = (try load(&d, old)) orelse return error.Limit;
    const y = (try load(&d, new)) orelse return error.Limit;
    const list = try changes(&d, x, y);
    try unified(&d, x, y, list);
    var added: u32 = 0;
    var removed: u32 = 0;
    for (list) |c| {
        added += c.b1 - c.b0;
        removed += c.a1 - c.a0;
    }
    return .{ .text = d.out.items, .added = added, .removed = removed };
}
