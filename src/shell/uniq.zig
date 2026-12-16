//! `uniq` as GNU coreutils 9.7 filters adjacent matching lines ("uniq invocation"): `-c`
//! counts, `-d` and `-u` select repeated or unique groups, `-D` and `--group` print every
//! line with optional separators, and `-f`, `-s`, `-w` and `-i` choose what compares. It reads
//! one input and writes to standard output or an output file.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
const max_len = std.math.maxInt(u32);

/// How `-D` and `--group` separate groups with an empty line.
const Separate = enum(u8) { none, prepend, append, separate, both };

const Options = struct {
    count: bool = false,
    repeated: bool = false,
    unique: bool = false,
    all: ?Separate = null,
    group: ?Separate = null,
    fields: u64 = 0,
    chars: u64 = 0,
    width: u64 = max_len,
    fold: bool = false,
    end: u8 = '\n',
    operands: std.ArrayList(Bytes) = .empty,
};

fn usage(sh: *Shell, text: Bytes) Error!u8 {
    assert(text.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    try sh.print(2, "uniq: {s}\nTry 'uniq --help' for more information.\n", .{text});
    return 1;
}

/// Reads a count option's value. GNU takes the largest value for one too large.
fn amount(sh: *Shell, what: Bytes, text: Bytes) Error!?u64 {
    assert(what.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const value = std.fmt.parseInt(u64, text, 10) catch |e| {
        if (e == error.Overflow) return max_len;
        try sh.print(2, "uniq: {s}: invalid number of {s}\n", .{ text, what });
        return null;
    };
    return @min(value, max_len);
}

fn mode(text: Bytes, grouping: bool) ?Separate {
    assert(text.len <= max_len);
    assert(@backingInt(Separate.both) == 4);
    const map = std.StaticStringMap(Separate).initComptime(.{
        .{ "none", .none },         .{ "prepend", .prepend }, .{ "append", .append },
        .{ "separate", .separate }, .{ "both", .both },
    });
    const value = map.get(text) orelse return null;
    if (grouping and value == .none) return null;
    if (!grouping and (value == .append or value == .both)) return null;
    return value;
}

/// Applies one long option. Returns a status after a usage error.
fn long(sh: *Shell, o: *Options, arg: Bytes, next: ?Bytes, used: *bool) Error!?u8 {
    assert(arg.len > 2);
    assert(!used.*);
    const name, const inline_value = if (std.mem.findScalar(u8, arg, '=')) |i|
        .{ arg[2..i], @as(?Bytes, arg[i + 1 ..]) }
    else
        .{ arg[2..], @as(?Bytes, null) };
    const map = std.StaticStringMap(u8).initComptime(.{
        .{ "count", 'c' },        .{ "repeated", 'd' },        .{ "unique", 'u' },
        .{ "ignore-case", 'i' },  .{ "zero-terminated", 'z' }, .{ "group", 'g' },
        .{ "all-repeated", 'D' }, .{ "skip-fields", 'f' },     .{ "skip-chars", 's' },
        .{ "check-chars", 'w' },
    });
    const which = map.get(name) orelse
        return try usage(sh, try sh.alloc().print("unrecognized option '{s}'", .{arg}));
    switch (which) {
        'c' => o.count = true,
        'd' => o.repeated = true,
        'u' => o.unique = true,
        'i' => o.fold = true,
        'z' => o.end = 0,
        'g' => o.group = mode(inline_value orelse "separate", true) orelse
            return try usage(sh, "invalid argument for '--group'"),
        'D' => o.all = mode(inline_value orelse "none", false) orelse
            return try usage(sh, "invalid argument for '--all-repeated'"),
        else => {
            const value = inline_value orelse value: {
                used.* = true;
                break :value next orelse return try usage(
                    sh,
                    try sh.alloc().print("option '--{s}' requires an argument", .{name}),
                );
            };
            if (!try number(sh, o, which, value)) return 1;
        },
    }
    return null;
}

fn number(sh: *Shell, o: *Options, which: u8, text: Bytes) Error!bool {
    assert(which == 'f' or which == 's' or which == 'w');
    assert(sh.frames.items.len <= interp.max_frames);
    const what: Bytes = switch (which) {
        'f' => "fields to skip",
        's' => "bytes to skip",
        else => "bytes to compare",
    };
    const value = try amount(sh, what, text) orelse return false;
    switch (which) {
        'f' => o.fields = value,
        's' => o.chars = value,
        else => o.width = value,
    }
    return true;
}

fn parse(sh: *Shell, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var i: u32 = 1;
    var done = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        const next: ?Bytes = if (i + 1 < argv.len) argv[i + 1] else null;
        if (done or arg.len < 2 or arg[0] != '-') {
            try o.operands.append(sh.alloc(), arg);
        } else if (std.mem.eql(u8, arg, "--")) {
            done = true;
        } else if (arg[1] == '-') {
            var used = false;
            if (try long(sh, o, arg, next, &used)) |status| return status;
            if (used) i += 1;
        } else {
            var k: u32 = 1;
            while (k < arg.len) : (k += 1) switch (arg[k]) {
                'c' => o.count = true,
                'd' => o.repeated = true,
                'u' => o.unique = true,
                'D' => o.all = .none,
                'i' => o.fold = true,
                'z' => o.end = 0,
                'f', 's', 'w' => |which| {
                    const value = if (k + 1 < arg.len) arg[k + 1 ..] else value: {
                        i += 1;
                        if (next == null) return try usage(sh, try sh.alloc().print(
                            "option requires an argument -- '{c}'",
                            .{which},
                        ));
                        break :value next.?;
                    };
                    if (!try number(sh, o, which, value)) return 1;
                    break;
                },
                else => |c| return try usage(sh, try sh.alloc().print(
                    "invalid option -- '{c}'",
                    .{c},
                )),
            };
        }
    }
    return null;
}

/// The part of a line that compares, after `-f` fields and `-s` characters, cut to `-w`.
fn key(o: *const Options, line: Bytes) Bytes {
    assert(line.len <= max_len);
    assert(o.width <= max_len);
    var i: u32 = 0;
    var field: u64 = 0;
    while (field < o.fields and i < line.len) : (field += 1) {
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        while (i < line.len and line[i] != ' ' and line[i] != '\t') i += 1;
    }
    i = @intCast(@min(line.len, i + o.chars));
    const rest = line[i..];
    return rest[0..@min(rest.len, o.width)];
}

fn same(o: *const Options, a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    if (o.fold) return std.ascii.eqlIgnoreCase(a, b);
    return std.mem.eql(u8, a, b);
}

/// `uniq [OPTION]... [INPUT [OUTPUT]]`.
pub fn uniq(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{};
    if (try parse(sh, argv, &o)) |status| return status;
    const operands = o.operands.items;
    if (operands.len > 2) {
        return usage(sh, try sh.alloc().print("extra operand '{s}'", .{operands[2]}));
    }
    if (o.group != null and (o.count or o.repeated or o.unique or o.all != null)) {
        return usage(sh, "--group is mutually exclusive with -c/-d/-D/-u");
    }
    if (o.count and o.all != null) {
        return usage(sh, "printing all duplicated lines and repeat counts is meaningless");
    }
    const path: Bytes = if (operands.len > 0) operands[0] else "-";
    const data = if (std.mem.eql(u8, path, "-")) sh.takeInput() else sh.readPath(
        sh.alloc(),
        path,
    ) catch |e| return builtins.toolError(sh, "uniq", path, e);
    var out: std.ArrayList(u8) = .empty;
    try filter(sh, &o, data, &out);
    if (operands.len < 2 or std.mem.eql(u8, operands[1], "-")) {
        try sh.write(1, out.items);
        return 0;
    }
    _ = sh.fileOp(.put, operands[1], out.items) catch |e| {
        return builtins.toolError(sh, "uniq", operands[1], e);
    };
    return 0;
}

/// Writes the groups of adjacent matching lines as the options select.
fn filter(sh: *Shell, o: *const Options, data: Bytes, out: *std.ArrayList(u8)) Error!void {
    assert(data.len <= max_len);
    assert(o.end == 0 or o.end == '\n');
    const a = sh.alloc();
    var lines: std.ArrayList(Bytes) = .empty;
    var it = std.mem.splitScalar(u8, data, o.end);
    while (it.next()) |line| try lines.append(a, line);
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len == 0) _ = lines.pop();
    var start: u32 = 0;
    var groups: u32 = 0;
    while (start < lines.items.len) {
        var stop: u32 = start + 1;
        const first = key(o, lines.items[start]);
        while (stop < lines.items.len and same(o, first, key(o, lines.items[stop]))) stop += 1;
        try group(o, a, lines.items[start..stop], groups, out);
        if (o.group != null or (o.all != null and stop - start > 1)) groups += 1;
        start = stop;
    }
    if (o.group) |g| if (groups > 0 and (g == .append or g == .both)) try out.append(a, o.end);
    assert(start == lines.items.len);
}

fn group(
    o: *const Options,
    a: std.mem.Allocator,
    lines: []const Bytes,
    index: u32,
    out: *std.ArrayList(u8),
) Error!void {
    assert(lines.len > 0);
    assert(lines.len <= max_len);
    const sep = o.group orelse o.all;
    if (sep) |s| {
        if (o.all != null and lines.len == 1) return;
        const before = s == .prepend or s == .both or
            (index > 0 and (s == .separate or s == .append));
        if (before and !(s == .append and index == 0)) try out.append(a, o.end);
        for (lines) |line| {
            try out.appendSlice(a, line);
            try out.append(a, o.end);
        }
        return;
    }
    const keep = if (lines.len == 1) !o.repeated else !o.unique;
    if (!keep) return;
    if (o.count) try out.print(a, "{d:>7} ", .{lines.len});
    try out.appendSlice(a, lines[0]);
    try out.append(a, o.end);
}
