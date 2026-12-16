//! `nl` as GNU coreutils 9.7 numbers lines ("nl invocation"): header, body and footer sections
//! split at `\:` delimiter lines, a numbering style for each (`a`, `t`, `n` or `pBRE`), `-l`
//! for runs of empty lines, and `-n`, `-w`, `-s`, `-v` and `-i` for the numbers. Several files
//! continue one numbering. A delimiter line prints as an empty line and restarts the numbers
//! unless `-p` is set.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const regex = @import("regex.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
const max_len = std.math.maxInt(u32);
/// The widest number field GNU accepts here, which bounds each line's padding.
const max_width = 1 << 16;

/// A section's numbering style: `a`ll, `t` non-empty, `n`one, or `p` lines matching `re`.
const Style = struct { kind: u8, re: ?regex.Regex = null };

const Options = struct {
    styles: [3]Style = .{ .{ .kind = 'n' }, .{ .kind = 't' }, .{ .kind = 'n' } },
    delim: [2]u8 = .{ '\\', ':' },
    delim_len: u32 = 2,
    increment: i64 = 1,
    blanks: i64 = 1,
    format: u8 = 'r',
    renumber: bool = true,
    separator: Bytes = "\t",
    start: i64 = 1,
    width: i64 = 6,
    files: std.ArrayList(Bytes) = .empty,
};

fn usage(sh: *Shell, comptime fmt: Bytes, args: anytype) Error!u8 {
    assert(fmt.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    try sh.print(2, "nl: " ++ fmt ++ "\nTry 'nl --help' for more information.\n", args);
    return 1;
}

fn style(sh: *Shell, text: Bytes) Error!?Style {
    assert(text.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    if (text.len == 1 and std.mem.findScalar(u8, "atn", text[0]) != null) {
        return .{ .kind = text[0] };
    }
    if (text.len == 0 or text[0] != 'p') return null;
    const a = sh.alloc();
    const ere = regex.fromBasic(a, text[1..]) catch return null;
    return .{ .kind = 'p', .re = regex.compile(a, ere, false) catch return null };
}

/// Applies one option's value. Returns a status after an invalid value.
fn value(sh: *Shell, o: *Options, which: u8, text: Bytes) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(text.len <= max_len);
    const q = "\u{2018}{s}\u{2019}";
    switch (which) {
        'b', 'h', 'f' => {
            const index: u32 = switch (which) {
                'h' => 0,
                'b' => 1,
                else => 2,
            };
            const names = [3]Bytes{ "header", "body", "footer" };
            o.styles[index] = try style(sh, text) orelse
                return try usage(sh, "invalid {s} numbering style: " ++ q, .{ names[index], text });
        },
        'd' => {
            if (text.len > 0) o.delim[0] = text[0];
            if (text.len > 1) o.delim[1] = text[1];
            o.delim_len = @intCast(@min(text.len, 2));
            if (text.len == 1) o.delim_len = 2;
        },
        'n' => {
            const map = std.StaticStringMap(u8).initComptime(.{
                .{ "ln", 'l' }, .{ "rn", 'r' }, .{ "rz", 'z' },
            });
            o.format = map.get(text) orelse
                return try usage(sh, "invalid line numbering format: " ++ q, .{text});
        },
        's' => o.separator = text,
        else => return number(sh, o, which, text),
    }
    return null;
}

fn number(sh: *Shell, o: *Options, which: u8, text: Bytes) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(std.mem.findScalar(u8, "ilvw", which) != null);
    const q = "\u{2018}{s}\u{2019}";
    const parsed = std.fmt.parseInt(i64, text, 10) catch null;
    const what: Bytes = switch (which) {
        'i' => "line number increment",
        'l' => "line number of blank lines",
        'v' => "starting line number",
        else => "line number field width",
    };
    const low: i64 = if (which == 'l' or which == 'w') 1 else std.math.minInt(i64) + 1;
    const n = parsed orelse low - 1;
    if (n < low or (which == 'w' and n > max_width)) {
        try sh.print(2, "nl: invalid {s}: " ++ q ++ "\n", .{ what, text });
        return 1;
    }
    switch (which) {
        'i' => o.increment = n,
        'l' => o.blanks = n,
        'v' => o.start = n,
        else => o.width = n,
    }
    return null;
}

fn long(sh: *Shell, o: *Options, arg: Bytes, next: ?Bytes, used: *bool) Error!?u8 {
    assert(arg.len > 2);
    assert(!used.*);
    const name, const inline_value = if (std.mem.findScalar(u8, arg, '=')) |i|
        .{ arg[2..i], @as(?Bytes, arg[i + 1 ..]) }
    else
        .{ arg[2..], @as(?Bytes, null) };
    const map = std.StaticStringMap(u8).initComptime(.{
        .{ "body-numbering", 'b' },   .{ "header-numbering", 'h' },
        .{ "footer-numbering", 'f' }, .{ "section-delimiter", 'd' },
        .{ "line-increment", 'i' },   .{ "join-blank-lines", 'l' },
        .{ "number-format", 'n' },    .{ "no-renumber", 'p' },
        .{ "number-separator", 's' }, .{ "starting-line-number", 'v' },
        .{ "number-width", 'w' },
    });
    const which = map.get(name) orelse
        return try usage(sh, "unrecognized option '{s}'", .{arg});
    if (which == 'p') {
        o.renumber = false;
        return null;
    }
    const text = inline_value orelse text: {
        used.* = true;
        break :text next orelse
            return try usage(sh, "option '--{s}' requires an argument", .{name});
    };
    return value(sh, o, which, text);
}

fn parse(sh: *Shell, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var i: u32 = 1;
    var done = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        const next: ?Bytes = if (i + 1 < argv.len) argv[i + 1] else null;
        var used = false;
        if (done or arg.len < 2 or arg[0] != '-') {
            try o.files.append(sh.alloc(), arg);
        } else if (std.mem.eql(u8, arg, "--")) {
            done = true;
        } else if (arg[1] == '-') {
            if (try long(sh, o, arg, next, &used)) |status| return status;
        } else {
            var k: u32 = 1;
            while (k < arg.len) : (k += 1) {
                const c = arg[k];
                if (c == 'p') {
                    o.renumber = false;
                    continue;
                }
                if (std.mem.findScalar(u8, "bhfdilnsvw", c) == null) {
                    return try usage(sh, "invalid option -- '{c}'", .{c});
                }
                const text = if (k + 1 < arg.len) arg[k + 1 ..] else text: {
                    used = true;
                    break :text next orelse
                        return try usage(sh, "option requires an argument -- '{c}'", .{c});
                };
                if (try value(sh, o, c, text)) |status| return status;
                break;
            }
        }
        if (used) i += 1;
    }
    return null;
}

/// `nl [OPTION]... [FILE]...`.
pub fn nl(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{};
    if (try parse(sh, argv, &o)) |status| return status;
    const a = sh.alloc();
    if (o.files.items.len == 0) try o.files.append(a, "-");
    var state: State = .{ .line = o.start };
    var status: u8 = 0;
    for (o.files.items) |path| {
        const data = if (std.mem.eql(u8, path, "-")) sh.takeInput() else sh.readPath(
            a,
            path,
        ) catch |e| {
            status = builtins.toolError(sh, "nl", path, e);
            continue;
        };
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, data, '\n');
        var left: u64 = data.len + 1;
        while (it.next()) |line| : (left -= 1) {
            if (it.index == null and line.len == 0) break;
            try state.put(&o, a, line, &out);
            assert(left > 0);
        }
        try sh.write(1, out.items);
    }
    return status;
}

/// The numbering that runs across files: the section, the next number, and empty lines seen.
const State = struct {
    section: u32 = 1,
    line: i64,
    blanks: i64 = 0,

    fn put(
        s: *State,
        o: *const Options,
        a: std.mem.Allocator,
        line: Bytes,
        out: *std.ArrayList(u8),
    ) Error!void {
        assert(s.section < 3);
        assert(line.len <= max_len);
        if (s.delimiter(o, line)) |section| {
            s.section = section;
            if (o.renumber) s.line = o.start;
            s.blanks = 0;
            try out.append(a, '\n');
            return;
        }
        const numbered = try s.numbers(o, a, line);
        const width: u32 = @intCast(o.width);
        if (numbered) {
            const n = s.line;
            const text = try a.print("{d}", .{n});
            const pad = width -| @as(u32, @intCast(text.len));
            switch (o.format) {
                'l' => {
                    try out.appendSlice(a, text);
                    try out.appendNTimes(a, ' ', pad);
                },
                'z' => try zeros(a, out, n, width),
                else => {
                    try out.appendNTimes(a, ' ', pad);
                    try out.appendSlice(a, text);
                },
            }
            try out.appendSlice(a, o.separator);
            s.line +%= o.increment;
        } else try out.appendNTimes(a, ' ', width + o.separator.len);
        try out.appendSlice(a, line);
        try out.append(a, '\n');
    }

    /// The section a delimiter line starts: 0 for the header, 1 the body, 2 the footer.
    fn delimiter(s: *const State, o: *const Options, line: Bytes) ?u32 {
        assert(s.section < 3);
        assert(o.delim_len <= 2);
        const d = o.delim[0..o.delim_len];
        if (d.len == 0 or line.len == 0 or line.len % d.len != 0) return null;
        const count = line.len / d.len;
        if (count > 3) return null;
        var k: u32 = 0;
        while (k < count) : (k += 1) {
            if (!std.mem.eql(u8, line[k * d.len ..][0..d.len], d)) return null;
        }
        return @intCast(3 - count);
    }

    fn numbers(s: *State, o: *const Options, a: std.mem.Allocator, line: Bytes) Error!bool {
        assert(s.section < 3);
        assert(o.blanks >= 1);
        const st = o.styles[s.section];
        switch (st.kind) {
            'a' => {
                if (line.len > 0) {
                    s.blanks = 0;
                    return true;
                }
                s.blanks += 1;
                if (s.blanks < o.blanks) return false;
                s.blanks = 0;
                return true;
            },
            't' => return line.len > 0,
            'p' => return (try regex.search(a, st.re.?, line)) != null,
            else => return false,
        }
    }
};

fn zeros(a: std.mem.Allocator, out: *std.ArrayList(u8), n: i64, width: u32) Error!void {
    assert(width >= 1);
    assert(width <= max_width);
    const digits = try a.print("{d}", .{@abs(n)});
    if (n < 0) try out.append(a, '-');
    const sign: u32 = if (n < 0) 1 else 0;
    const pad = width -| sign -| @as(u32, @intCast(digits.len));
    try out.appendNTimes(a, '0', pad);
    try out.appendSlice(a, digits);
}
