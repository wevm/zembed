//! `cut` as GNU coreutils 9.4 selects bytes, characters and fields ("cut invocation"),
//! with `--complement` and `--output-delimiter`, and BSD's `-w`, which splits fields on runs
//! of blanks. Each file operand reads whole, and `-` is standard input. In a UTF-8 locale
//! `-c` counts characters, as BSD cut does, where GNU 9.4 counts bytes.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
const max_len = std.math.maxInt(u32);
/// The most ranges one list holds.
const max_spans = 256;
/// The end of an open range, as `3-`.
const open_end = std.math.maxInt(u32);

const Mode = enum(u8) { none, bytes, chars, fields };

const Options = struct {
    mode: Mode = .none,
    list: Bytes = "",
    delimiter: ?Bytes = null,
    output: ?Bytes = null,
    complement: bool = false,
    only: bool = false,
    blanks: bool = false,
    end: u8 = '\n',
    files: []const Bytes = &.{},
};

const Ranges = struct {
    spans: [max_spans][2]u32 = undefined,
    len: u32 = 0,
    complement: bool = false,

    fn selected(r: *const Ranges, index: u32) bool {
        assert(r.len <= max_spans);
        assert(index > 0);
        for (r.spans[0..r.len]) |span| {
            if (span[0] <= index and index <= span[1]) return !r.complement;
        }
        return r.complement;
    }
};

/// Prints the selected parts of each line of its files.
pub fn cut(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{};
    if (try parse(sh, argv, &o)) |status| return status;
    var r: Ranges = .{ .complement = o.complement };
    if (try ranges(sh, &o, &r)) |status| return status;
    const a = sh.alloc();
    var status: u8 = 0;
    const files: []const Bytes = if (o.files.len == 0) &.{"-"} else o.files;
    for (files) |path| {
        const stdin = std.mem.eql(u8, path, "-");
        const data = if (stdin) sh.takeInput() else sh.readPath(a, path) catch |e| {
            status = builtins.toolError(sh, "cut", path, e);
            continue;
        };
        var job: Job = .{ .a = a, .o = &o, .r = &r, .chars = utf8(sh) };
        try job.lines(data);
        try sh.write(1, job.out.items);
    }
    return status;
}

fn utf8(sh: *Shell) bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const locale = for ([_]Bytes{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
        const v = sh.scalar(name) orelse continue;
        if (v.len > 0) break v;
    } else "";
    return std.ascii.findIgnoreCase(locale, "utf-8") != null or
        std.ascii.findIgnoreCase(locale, "utf8") != null;
}

fn usage(sh: *Shell, comptime message: Bytes) Error!u8 {
    assert(message.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    try sh.write(2, "cut: " ++ message ++ "\nTry 'cut --help' for more information.\n");
    return 1;
}

const long_options = [_]struct { Bytes, u8 }{
    .{ "bytes", 'b' },      .{ "characters", 'c' },       .{ "fields", 'f' },
    .{ "delimiter", 'd' },  .{ "only-delimited", 's' },   .{ "zero-terminated", 'z' },
    .{ "complement", 'C' }, .{ "output-delimiter", 'O' },
};

/// Parses the options. Returns a status when they end the command.
fn parse(sh: *Shell, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(argv.len > 0);
    assert(o.files.len == 0);
    var files: std.ArrayList(Bytes) = .empty;
    var i: u32 = 1;
    var done = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (done or arg.len < 2 or arg[0] != '-') {
            try files.append(sh.alloc(), arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            done = true;
            continue;
        }
        if (arg[1] == '-') {
            const name, const inline_value = std.mem.cutScalar(u8, arg[2..], '=') orelse
                .{ arg[2..], null };
            const key = for (long_options) |entry| {
                if (std.mem.startsWith(u8, entry[0], name)) break entry[1];
            } else return try usage(sh, "unrecognized option");
            const takes = std.mem.findScalar(u8, "bcfdO", key) != null;
            const v: ?Bytes = if (!takes) null else inline_value orelse blk: {
                i += 1;
                break :blk if (i < argv.len) argv[i] else return try usage(sh, "option " ++
                    "requires an argument");
            };
            if (try apply(sh, o, key, v)) |s| return s;
            continue;
        }
        if (try shorts(sh, o, argv, &i)) |s| return s;
    }
    o.files = files.items;
    return null;
}

/// Applies a cluster of short options in `argv[i]`, taking a value from the next word.
fn shorts(sh: *Shell, o: *Options, argv: []const Bytes, i: *u32) Error!?u8 {
    assert(i.* < argv.len);
    const arg = argv[i.*];
    assert(arg.len > 1);
    var k: u32 = 1;
    while (k < arg.len) : (k += 1) {
        const key = arg[k];
        if (std.mem.findScalar(u8, "bcfd", key) == null) {
            if (try apply(sh, o, key, null)) |s| return s;
            continue;
        }
        const v = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
            i.* += 1;
            break :blk if (i.* < argv.len) argv[i.*] else return try usage(sh, "option " ++
                "requires an argument");
        };
        return try apply(sh, o, key, v);
    }
    return null;
}

fn apply(sh: *Shell, o: *Options, key: u8, v: ?Bytes) Error!?u8 {
    assert(key != 0);
    assert(o.list.len <= max_len);
    switch (key) {
        'b', 'c', 'f' => {
            if (o.mode != .none) return try usage(sh, "only one list may be specified");
            o.mode = switch (key) {
                'b' => .bytes,
                'c' => .chars,
                else => .fields,
            };
            o.list = v.?;
        },
        'd' => o.delimiter = v.?,
        'O' => o.output = v.?,
        's' => o.only = true,
        'z' => o.end = 0,
        'C' => o.complement = true,
        'w' => o.blanks = true,
        'n' => {},
        else => return try usage(sh, "invalid option"),
    }
    return null;
}

/// Checks the options against each other and parses the list into `r`.
fn ranges(sh: *Shell, o: *const Options, r: *Ranges) Error!?u8 {
    assert(r.len == 0);
    assert(o.list.len <= max_len);
    if (o.mode == .none) {
        return try usage(sh, "you must specify a list of bytes, characters, or fields");
    }
    const fields = o.mode == .fields;
    if (o.delimiter != null and !fields) {
        return try usage(sh, "an input delimiter may be specified only when operating on fields");
    }
    if (o.only and !fields) {
        return try usage(sh, "suppressing non-delimited lines makes sense\n\tonly when " ++
            "operating on fields");
    }
    if (o.delimiter) |d| if (d.len > 1) return try usage(sh, "the delimiter must be a " ++
        "single character");
    var it = std.mem.splitAny(u8, o.list, ", ");
    while (it.next()) |span| {
        if (r.len == max_spans) return try usage(sh, "too many ranges");
        if (std.mem.eql(u8, span, "-")) return try usage(sh, "invalid range with no endpoint: -");
        const left, const right = std.mem.cutScalar(u8, span, '-') orelse .{ span, span };
        const lo = if (left.len == 0) 1 else number(left) orelse return try invalid(sh, fields);
        const hi = if (right.len == 0) open_end else number(right) orelse
            return try invalid(sh, fields);
        if (lo == 0 or hi == 0) {
            if (fields) return try usage(sh, "fields are numbered from 1");
            return try usage(sh, "byte/character positions are numbered from 1");
        }
        if (lo > hi) return try usage(sh, "invalid decreasing range");
        r.spans[r.len] = .{ lo, hi };
        r.len += 1;
    }
    return null;
}

fn invalid(sh: *Shell, fields: bool) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    if (fields) return usage(sh, "invalid field value");
    assert(!fields);
    return usage(sh, "invalid byte or character range");
}

fn number(s: Bytes) ?u32 {
    assert(s.len <= max_len);
    if (s.len == 0) return null;
    assert(s.len > 0);
    for (s) |ch| if (!std.ascii.isDigit(ch)) return null;
    return std.fmt.parseInt(u32, s, 10) catch open_end;
}

/// One file's selection: the options, the ranges and the output it appends to.
const Job = struct {
    a: Allocator,
    out: std.ArrayList(u8) = .empty,
    o: *const Options,
    r: *const Ranges,
    chars: bool,

    fn lines(j: *Job, data: Bytes) Error!void {
        assert(data.len <= max_len);
        assert(j.r.len <= max_spans);
        var rest = data;
        while (rest.len > 0) {
            const line, rest = std.mem.cutScalar(u8, rest, j.o.end) orelse .{ rest, "" };
            const kept = if (j.o.mode == .fields) try j.fields(line) else try j.positions(line);
            if (kept) try j.out.append(j.a, j.o.end);
        }
    }

    /// Appends the selected bytes or characters of a line, with the output delimiter
    /// between separate runs.
    fn positions(j: *Job, line: Bytes) Error!bool {
        assert(line.len <= max_len);
        assert(j.r.len <= max_spans);
        const chars = j.chars and j.o.mode == .chars;
        var index: u32 = 0;
        var at: u32 = 0;
        var last: u32 = 0;
        while (at < line.len) {
            const lead = std.unicode.utf8ByteSequenceLength(line[at]) catch 1;
            const size: u32 = if (chars) lead else 1;
            const end: u32 = @intCast(@min(line.len, at + size));
            index += 1;
            if (j.r.selected(index)) {
                const apart = last != 0 and last + 1 != index;
                if (j.o.output) |sep| if (apart) try j.out.appendSlice(j.a, sep);
                try j.out.appendSlice(j.a, line[at..end]);
                last = index;
            }
            at = end;
        }
        return true;
    }

    fn stop(j: *const Job, line: Bytes, at: u32, delimiter: u8) u32 {
        assert(at <= line.len);
        assert(j.r.len <= max_spans);
        const found = if (j.o.blanks)
            std.mem.findAnyPos(u8, line, at, " \t")
        else
            std.mem.findScalarPos(u8, line, at, delimiter);
        return @intCast(found orelse line.len);
    }

    /// Appends the selected fields of a line. Returns false for a line `-s` drops.
    fn fields(j: *Job, line: Bytes) Error!bool {
        assert(line.len <= max_len);
        assert(j.r.len <= max_spans);
        const d = j.o.delimiter orelse "\t";
        const delimiter: u8 = if (d.len == 0) 0 else d[0];
        if (j.stop(line, 0, delimiter) == line.len) {
            if (j.o.only) return false;
            try j.out.appendSlice(j.a, line);
            return true;
        }
        const sep: Bytes = j.o.output orelse if (j.o.blanks) "\t" else d[0..1];
        var index: u32 = 0;
        var first = true;
        var at: u32 = 0;
        while (at <= line.len) {
            const end = j.stop(line, at, delimiter);
            index += 1;
            if (j.r.selected(index)) {
                if (!first) try j.out.appendSlice(j.a, sep);
                first = false;
                try j.out.appendSlice(j.a, line[at..end]);
            }
            if (end == line.len) break;
            at = end + 1;
            while (j.o.blanks and at < line.len and (line[at] == ' ' or line[at] == '\t')) at += 1;
        }
        return true;
    }
};
