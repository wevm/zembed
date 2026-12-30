//! The `xargs` command, as GNU findutils 4.10 behaves: items split by blanks with quotes and
//! backslashes, or by NUL or one byte, grouped by count, line, size or replacement string.
//! GNU find manual, "Invoking xargs".
//!
//! The commands run as one shell script in a subshell, which maps their statuses to xargs's:
//! 123 when one failed, 124 and a message when one exited 255, 125 when a signal killed one.
//! Empty input runs no command, as BSD xargs does and the corpus expects (D1170).
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const interp = @import("interp.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

/// The most items one input yields.
const max_items = 1 << 20;

const Options = struct {
    delim: ?u8 = null,
    max_args: ?u32 = null,
    max_lines: ?u32 = null,
    max_chars: u32 = 128 * 1024,
    replace: ?Bytes = null,
    eof: ?Bytes = null,
    file: ?Bytes = null,
    trace: bool = false,
    command: []const Bytes = &.{},
};

const Item = struct { text: Bytes, line_end: bool };

fn fail(sh: *Shell, comptime fmt: []const u8, args: anytype) u8 {
    const text = sh.alloc().print("xargs: " ++ fmt ++ "\n", args) catch return 1;
    sh.write(2, text) catch {};
    assert(text.len > 7);
    assert(std.mem.startsWith(u8, text, "xargs: "));
    return 1;
}

fn eql(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

fn count(sh: *Shell, text: Bytes, name: Bytes) ?u32 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const n = std.fmt.parseInt(u32, text, 10) catch {
        _ = fail(sh, "invalid number \"{s}\" for -{s} option", .{ text, name });
        return null;
    };
    if (n == 0) {
        _ = fail(sh, "value {s} for -{s} option should be >= 1", .{ text, name });
        return null;
    }
    return n;
}

/// The value of an option: the rest of the word, or the next word.
fn value(argv: []const Bytes, k: *u32, rest: Bytes) ?Bytes {
    assert(argv.len <= max_len);
    assert(k.* < argv.len);
    if (rest.len > 0) return rest;
    if (k.* + 1 >= argv.len) return null;
    k.* += 1;
    return argv[k.*];
}

fn unescape(text: Bytes) ?u8 {
    assert(text.len <= max_len);
    if (text.len == 1) return text[0];
    assert(text.len != 1);
    if (text.len == 2 and text[0] == '\\') return switch (text[1]) {
        't' => '\t',
        'n' => '\n',
        '0' => 0,
        '\\' => '\\',
        else => null,
    };
    return null;
}

const longs = std.StaticStringMap(u8).initComptime(.{
    .{ "null", '0' },            .{ "delimiter", 'd' }, .{ "max-args", 'n' },
    .{ "max-lines", 'L' },       .{ "max-chars", 's' }, .{ "replace", 'i' },
    .{ "eof", 'e' },             .{ "arg-file", 'a' },  .{ "verbose", 't' },
    .{ "no-run-if-empty", 'r' }, .{ "max-procs", 'P' }, .{ "exit", 'x' },
    .{ "interactive", 'p' },     .{ "open-tty", 'o' },
});

/// Reads the options before the command. Returns a status after an error.
fn parseArgs(sh: *Shell, argv: []const Bytes, o: *Options) ?u8 {
    assert(argv.len > 0);
    var k: u32 = 1;
    while (k < argv.len) : (k += 1) {
        const arg = argv[k];
        if (eql(arg, "--")) {
            k += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;
        var letter = arg[1];
        var rest = arg[2..];
        if (letter == '-') {
            const eq = std.mem.findScalar(u8, arg, '=');
            letter = longs.get(arg[2 .. eq orelse arg.len]) orelse
                return fail(sh, "unrecognized option '{s}'", .{arg});
            rest = if (eq) |e| arg[e + 1 ..] else "";
            if (eq == null and std.mem.findScalar(u8, "0txrpo", letter) == null and
                letter != 'i' and letter != 'e')
            {
                if (k + 1 >= argv.len) return fail(sh, "option '{s}' requires an argument", .{arg});
                k += 1;
                rest = argv[k];
            }
        }
        if (option(sh, o, argv, &k, letter, rest)) |status| return status;
    }
    o.command = if (k < argv.len) argv[k..] else &.{"echo"};
    assert(o.command.len > 0);
    return null;
}

fn option(sh: *Shell, o: *Options, argv: []const Bytes, k: *u32, letter: u8, rest: Bytes) ?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(k.* < argv.len);
    switch (letter) {
        '0' => o.delim = 0,
        't' => o.trace = true,
        'r', 'x', 'p', 'o' => {},
        'i' => o.replace = if (rest.len > 0) rest else "{}",
        'e' => o.eof = if (rest.len > 0) rest else null,
        'l' => o.max_lines = if (rest.len > 0) count(sh, rest, "l") orelse return 1 else 1,
        'd', 'n', 'L', 's', 'I', 'E', 'a', 'P' => {
            const v = value(argv, k, rest) orelse
                return fail(sh, "option requires an argument -- '{c}'", .{letter});
            switch (letter) {
                'd' => o.delim = unescape(v) orelse
                    return fail(sh, "invalid input delimiter specification {s}", .{v}),
                'n' => o.max_args = count(sh, v, "n") orelse return 1,
                'L' => o.max_lines = count(sh, v, "L") orelse return 1,
                's' => o.max_chars = count(sh, v, "s") orelse return 1,
                'I' => o.replace = v,
                'E' => o.eof = v,
                'a' => o.file = v,
                else => {},
            }
        },
        else => return fail(sh, "invalid option -- '{c}'", .{letter}),
    }
    return null;
}

/// Splits input on blanks and newlines, with quotes and backslashes. In line mode only
/// newlines end an item. Returns null after an unmatched quote.
fn splitBlanks(sh: *Shell, a: Allocator, data: Bytes, o: Options) Error!?[]Item {
    assert(sh.frames.items.len <= interp.max_frames);
    var items: std.ArrayList(Item) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var has = false;
    var i: u32 = 0;
    const lines = o.replace != null;
    while (i < data.len) : (i += 1) {
        if (items.items.len >= max_items) return error.Limit;
        assert(items.items.len < max_items);
        const c = data[i];
        if (c == '\n' or (!lines and (c == ' ' or c == '\t'))) {
            if (has) {
                if (o.eof) |e| if (eql(cur.items, e)) break;
                const blank_before = i > 0 and (data[i - 1] == ' ' or data[i - 1] == '\t');
                const end = c == '\n' and !(blank_before and o.max_lines != null);
                try items.append(a, .{ .text = try cur.toOwnedSlice(a), .line_end = end });
                has = false;
            } else if (c == '\n' and items.items.len > 0 and !lines) {
                const blank_before = i > 0 and (data[i - 1] == ' ' or data[i - 1] == '\t');
                const joined = blank_before and o.max_lines != null;
                if (!joined) items.items[items.items.len - 1].line_end = true;
            }
            continue;
        }
        if (lines and !has and (c == ' ' or c == '\t')) continue;
        has = true;
        if (c == '\\' and i + 1 < data.len) {
            i += 1;
            try cur.append(a, data[i]);
        } else if (c == '\'' or c == '"') {
            const close = std.mem.findScalarPos(u8, data, i + 1, c);
            const nl = std.mem.findScalarPos(u8, data, i + 1, '\n');
            if (close == null or (nl != null and nl.? < close.?)) {
                const which = if (c == '\'') "single" else "double";
                _ = fail(sh, "unmatched {s} quote; by default quotes are special to xargs " ++
                    "unless you use the -0 option", .{which});
                return null;
            }
            try cur.appendSlice(a, data[i + 1 .. close.?]);
            i = @intCast(close.?);
        } else try cur.append(a, c);
    }
    if (has and !(o.eof != null and eql(cur.items, o.eof.?)))
        try items.append(a, .{ .text = cur.items, .line_end = true });
    assert(items.items.len <= max_items);
    return items.items;
}

/// Splits input on one byte, with no quoting. A final empty item is dropped.
fn splitDelim(a: Allocator, data: Bytes, delim: u8) Error![]Item {
    assert(data.len <= max_len);
    var items: std.ArrayList(Item) = .empty;
    var it = std.mem.splitScalar(u8, data, delim);
    while (it.next()) |part| {
        if (items.items.len >= max_items) return error.Limit;
        if (it.peek() == null and part.len == 0) break;
        try items.append(a, .{ .text = part, .line_end = true });
    }
    assert(items.items.len <= max_items);
    return items.items;
}

fn quote(a: Allocator, out: *std.ArrayList(u8), text: Bytes) Error!void {
    assert(text.len <= max_len);
    try out.append(a, '\'');
    for (text) |c| {
        if (c == '\'') try out.appendSlice(a, "'\\''") else try out.append(a, c);
    }
    try out.append(a, '\'');
    assert(out.items.len >= 2);
}

/// Runs `xargs`. Returns null when its commands run as frames on the shell.
pub fn xargs(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const a = sh.alloc();
    var o: Options = .{};
    if (parseArgs(sh, argv, &o)) |status| return status;
    const data = if (o.file) |path| sh.readPath(a, path) catch
        return fail(sh, "{s}: No such file or directory", .{path}) else sh.takeInput();
    const items = if (o.delim) |d|
        try splitDelim(a, data, d)
    else
        (try splitBlanks(sh, a, data, o)) orelse return 1;
    if (items.len == 0) return 0;
    assert(items.len != 0);
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "( __xargs_status=0\n");
    if (o.replace) |r| {
        // An empty replacement string stands once in an empty argument and without end in any
        // other, which GNU xargs refuses. It never stands in the command's name.
        for (items) |item| {
            var line: std.ArrayList(Bytes) = .empty;
            for (o.command, 0..) |arg, k| {
                if (r.len > 0) {
                    try line.append(a, try std.mem.replaceOwned(u8, a, arg, r, item.text));
                } else if (k == 0) {
                    try line.append(a, arg);
                } else if (arg.len == 0) {
                    try line.append(a, item.text);
                } else return fail(sh, "command too long", .{});
            }
            try command(a, &s, line.items, &.{}, o);
        }
    } else try group(a, &s, items, o);
    try s.appendSlice(a, "exit $__xargs_status )\n");
    try sh.pushProgram(s.items, .eval);
    return null;
}

/// Groups items into commands by count, line and size.
fn group(a: Allocator, s: *std.ArrayList(u8), items: []const Item, o: Options) Error!void {
    assert(items.len > 0);
    var base: u32 = 0;
    for (o.command) |arg| base += @intCast(arg.len + 1);
    var start: u32 = 0;
    while (start < items.len) {
        var end = start;
        var lines: u32 = 0;
        var size = base;
        while (end < items.len) : (end += 1) {
            if (o.max_args) |m| if (end - start >= m) break;
            if (o.max_lines) |m| if (lines >= m) break;
            if (size + items[end].text.len + 1 > o.max_chars and end > start) break;
            // An argument that does not fit even alone ends xargs, as GNU's does.
            if (size + items[end].text.len + 1 > o.max_chars) {
                try s.appendSlice(a, "printf '%s\\n' 'xargs: argument line too long' >&2; exit 1\n");
                return;
            }
            size += @intCast(items[end].text.len + 1);
            if (items[end].line_end) lines += 1;
        }
        var args: std.ArrayList(Bytes) = .empty;
        for (items[start..end]) |item| try args.append(a, item.text);
        try command(a, s, o.command, args.items, o);
        start = end;
    }
    assert(start == items.len);
}

/// Writes one command and the check that maps its status to xargs's.
fn command(
    a: Allocator,
    s: *std.ArrayList(u8),
    cmd: []const Bytes,
    args: []const Bytes,
    o: Options,
) Error!void {
    assert(cmd.len <= max_len);
    assert(cmd.len > 0);
    if (o.trace) {
        const all = try std.mem.concat(a, Bytes, &.{ cmd, args });
        try s.appendSlice(a, "printf '%s\\n' ");
        try quote(a, s, try std.mem.join(a, " ", all));
        try s.appendSlice(a, " >&2\n");
    }
    for (cmd) |arg| {
        try quote(a, s, arg);
        try s.append(a, ' ');
        assert(s.items.len > 0);
    }
    for (args) |arg| {
        try quote(a, s, arg);
        try s.append(a, ' ');
    }
    if (o.file == null) try s.appendSlice(a, "</dev/null ");
    try s.appendSlice(a, "|| { __xargs_r=$?; case $__xargs_r in 255) printf '%s\\n' ");
    try quote(a, s, try a.print("xargs: {s}: exited with status 255; aborting", .{cmd[0]}));
    try s.appendSlice(a, " >&2; exit 124;; 126|127) exit $__xargs_r;; esac; " ++
        "[ $__xargs_r -gt 128 ] && exit 125; __xargs_status=123; }\n");
}
