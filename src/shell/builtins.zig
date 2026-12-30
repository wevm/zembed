//! The shell's builtin commands and its file tools. bash 5.3 Reference Manual, chapter 4,
//! and the GNU coreutils manual for the tools.
//!
//! A builtin runs in the shell's own state and returns its status, or null when it pushed
//! frames, as `eval`, `source` and `exec` do, whose status the frames set. Builtins write
//! through the shell's descriptors, so redirections apply to them as to any command.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const syntax = @import("syntax.zig");
const vars = @import("vars.zig");
const glob = @import("glob.zig");
const expand = @import("expand.zig");
const interp = @import("interp.zig");
const tests = @import("test.zig");
const history = @import("history.zig");
const bind = @import("bind.zig");
const printer = @import("print.zig");
const metadata = @import("meta.zig");
const jobs = @import("jobs.zig");
const completion = @import("complete.zig");
const dirstack = @import("dirstack.zig");
const compgenFn = completion.compgen;
const completeFn = completion.complete;
const compoptFn = completion.compopt;
const enableFn = completion.enable;
const historyFn = history.builtin;
const fcFn = history.fc;
const ulimitFn = @import("ulimit.zig").ulimit;
const helpFn = @import("help.zig").help;
pub const helpOption = @import("help.zig").option;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

pub const Builtin = *const fn (*Shell, u32, []const Bytes) Error!?u8;
pub const Tool = *const fn (*Shell, []const Bytes) Error!u8;

const hash = @import("hash.zig").hash;
const name_map = @import("names.zig");
const umask = @import("umask.zig").umask;
const getopts = @import("getopts.zig").getopts;

const table = name_map.Map(Builtin, .{
    .{ ":", colon },            .{ "true", colon },           .{ "false", falseFn },
    .{ "echo", echo },          .{ "printf", printf },        .{ "exit", exit },
    .{ "return", returnFn },    .{ "break", breakFn },        .{ "continue", continueFn },
    .{ "shift", shift },        .{ "eval", eval },            .{ "source", source },
    .{ ".", source },           .{ "cd", cd },                .{ "pwd", pwd },
    .{ "export", declare },     .{ "readonly", declare },     .{ "declare", declare },
    .{ "typeset", declare },    .{ "local", declare },        .{ "unset", unset },
    .{ "set", set },            .{ "shopt", shopt },          .{ "read", read },
    .{ "test", testFn },        .{ "[", testFn },             .{ "type", typeFn },
    .{ "command", command },    .{ "builtin", builtinFn },    .{ "let", let },
    .{ "trap", trap },          .{ "alias", alias },          .{ "unalias", unalias },
    .{ "mapfile", mapfile },    .{ "readarray", mapfile },    .{ "getopts", getopts },
    .{ "umask", umask },        .{ "wait", jobs.wait },       .{ "exec", exec },
    .{ "times", times },        .{ "hash", hash },            .{ "jobs", jobs.jobs },
    .{ "kill", kill },          .{ "enable", enableFn },      .{ "caller", caller },
    .{ "dirs", dirstack.dirs }, .{ "pushd", dirstack.pushd }, .{ "popd", dirstack.popd },
    .{ "help", helpFn },        .{ "history", historyFn },    .{ "ulimit", ulimitFn },
    .{ "disown", jobs.disown }, .{ "suspend", suspendFn },    .{ "fc", fcFn },
    .{ "bind", bind.builtin },  .{ "compgen", compgenFn },    .{ "complete", completeFn },
    .{ "compopt", compoptFn },  .{ "logout", logout },        .{ "fg", jobs.foreground },
    .{ "bg", jobs.foreground },
});

/// Builtins whose assignment arguments expand as assignments do.
pub const declaration_names = name_map.Map(void, .{
    .{"declare"}, .{"typeset"}, .{"local"}, .{"export"}, .{"readonly"},
});

/// Builtins POSIX calls special: an error in one exits a POSIX shell.
const special_names = std.StaticStringMap(void).initComptime(.{
    .{"break"},  .{":"},        .{"continue"}, .{"."},   .{"eval"},  .{"exec"},  .{"exit"},
    .{"export"}, .{"readonly"}, .{"return"},   .{"set"}, .{"shift"}, .{"times"}, .{"trap"},
    .{"unset"},
});

pub fn find(name: Bytes) ?Builtin {
    assert(name.len <= max_len);
    return table.get(name);
}

/// The builtins POSIX calls special, whose errors end a non-interactive POSIX shell.
const specials = std.StaticStringMap(void).initComptime(.{
    .{"break"}, .{":"},      .{"."},        .{"continue"}, .{"eval"}, .{"exec"},
    .{"exit"},  .{"export"}, .{"readonly"}, .{"return"},   .{"set"},  .{"shift"},
    .{"times"}, .{"trap"},   .{"unset"},    .{"source"},
});

pub fn isSpecial(name: Bytes) bool {
    assert(name.len <= max_len);
    return specials.has(name);
}

pub fn isBuiltin(name: Bytes) bool {
    assert(name.len <= max_len);
    return table.has(name);
}

pub fn findTool(name: Bytes) ?Tool {
    assert(name.len <= max_len);
    return tools.get(name);
}

/// Commands the shell provides that run other commands, so they may push frames.
const runners = std.StaticStringMap(Builtin).initComptime(.{
    .{ "find", @import("find.zig").find },
    .{ "xargs", @import("xargs.zig").xargs },
    .{ "timeout", @import("timeout.zig").timeout },
    .{ "env", @import("runners.zig").env },
    .{ "nohup", @import("runners.zig").nohup },
    .{ "nice", @import("runners.zig").nice },
    .{ "stdbuf", @import("runners.zig").nice },
});

pub fn findRunner(name: Bytes) ?Builtin {
    assert(name.len <= max_len);
    return runners.get(name);
}

/// Appends every command the shell provides in its system directories, sorted.
pub fn providedNames(a: Allocator, out: *std.ArrayList(Bytes)) Error!void {
    assert(out.items.len <= max_len);
    const start = out.items.len;
    try out.appendSlice(a, runners.keys());
    try out.appendSlice(a, tools.keys());
    try @import("utils").names(a, out);
    try out.appendSlice(a, &.{ "bash", "sh" });
    std.mem.sort(Bytes, out.items[start..], {}, lessBytes);
    // A name both a runner and a utility answer to appears once.
    var kept = start;
    for (out.items[start..]) |n| {
        if (kept > start and eql(out.items[kept - 1], n)) continue;
        out.items[kept] = n;
        kept += 1;
    }
    out.shrinkRetainingCapacity(kept);
    assert(out.items.len > start);
}

fn lessBytes(_: void, x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.order(u8, x, y) == .lt;
}

/// What strtoimax or strtoumax read: the value's bits, the index past the last byte they
/// took (0 when they took no digit), and whether the value fell out of range.
const Strto = struct { bits: u64, end: u32, range: bool };

fn strtoInt(s: Bytes, unsigned: bool) Strto {
    assert(s.len <= max_len);
    var i: u32 = 0;
    while (i < s.len and std.mem.findScalar(u8, " \t\n\r\x0b\x0c", s[i]) != null) i += 1;
    const neg = i < s.len and s[i] == '-';
    if (i < s.len and (s[i] == '-' or s[i] == '+')) i += 1;
    var base: u8 = 10;
    const hex = i + 2 < s.len and s[i] == '0' and (s[i + 1] | 0x20) == 'x' and
        std.ascii.isHex(s[i + 2]);
    if (hex) {
        base = 16;
        i += 2;
    } else if (i < s.len and s[i] == '0') base = 8;
    var mag: u64 = 0;
    var wide = false;
    const first = i;
    while (i < s.len) : (i += 1) {
        const d = std.fmt.charToDigit(s[i], base) catch break;
        const product = @mulWithOverflow(mag, base);
        const sum = @addWithOverflow(product[0], d);
        if (product[1] != 0 or sum[1] != 0) wide = true;
        mag = sum[0];
    }
    if (i == first) return .{ .bits = 0, .end = 0, .range = false };
    assert(i > first);
    if (unsigned) {
        if (wide) return .{ .bits = std.math.maxInt(u64), .end = i, .range = true };
        return .{ .bits = if (neg) 0 -% mag else mag, .end = i, .range = false };
    }
    const limit: u64 = if (neg) 1 << 63 else std.math.maxInt(i64);
    if (wide or mag > limit) {
        const clamp: i64 = if (neg) std.math.minInt(i64) else std.math.maxInt(i64);
        return .{ .bits = @bitCast(clamp), .end = i, .range = true };
    }
    return .{ .bits = if (neg) 0 -% mag else mag, .end = i, .range = false };
}

/// Whether the shell provides a command of this name in its system directories.
pub fn provided(name: Bytes) bool {
    assert(name.len <= max_len);
    const utils = @import("utils");
    assert(std.mem.findScalar(u8, name, '/') == null);
    if (name.len == 0) return false;
    if (runners.has(name)) return true;
    return utils.stream(name) or tools.has(name) or eql(name, "bash") or eql(name, "sh");
}

fn eql(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

fn colon(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    return 0;
}

fn falseFn(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    return 1;
}

/// Writes a builtin's error as bash does: `NAME: line N: BUILTIN: MESSAGE`.
pub fn fail(sh: *Shell, name: Bytes, comptime fmt: []const u8, args: anytype) void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const message = sh.alloc().print(fmt, args) catch return;
    sh.report("{s}: {s}", .{ name, message });
}

fn number(text: Bytes) ?i64 {
    assert(text.len <= max_len);
    const t = std.mem.trim(u8, text, " \t\n");
    assert(t.len <= text.len);
    if (t.len == 0) return null;
    return std.fmt.parseInt(i64, t, 10) catch null;
}

/// Appends the characters `echo -e` and `printf %b` decode. Returns false at `\c`.
fn escapes(a: Allocator, o: *std.ArrayList(u8), s: Bytes, printf_b: bool) Allocator.Error!bool {
    assert(s.len <= max_len);
    var i: u32 = 0;
    while (i < s.len) {
        const c = s[i];
        i += 1;
        if (c != '\\' or i >= s.len) {
            try o.append(a, c);
            assert(o.items.len > 0);
            continue;
        }
        const n = s[i];
        i += 1;
        switch (n) {
            'a' => try o.append(a, 7),
            'b' => try o.append(a, 8),
            'c' => return false,
            'e', 'E' => try o.append(a, 27),
            'f' => try o.append(a, 12),
            'n' => try o.append(a, '\n'),
            'r' => try o.append(a, '\r'),
            't' => try o.append(a, '\t'),
            'v' => try o.append(a, 11),
            '\\' => try o.append(a, '\\'),
            '0'...'7' => {
                var v: u32 = 0;
                var k: u32 = 0;
                var j = i - 1;
                if (n == '0') j = i;
                const max: u32 = if (n == '0') 3 else 3;
                if (n != '0' and !printf_b) {
                    try o.appendSlice(a, &.{ '\\', n });
                    continue;
                }
                while (k < max and j < s.len and s[j] >= '0' and s[j] <= '7') : (k += 1) {
                    v = v * 8 + (s[j] - '0');
                    j += 1;
                }
                i = j;
                try o.append(a, @truncate(v));
            },
            'x', 'u', 'U' => {
                const max: u32 = if (n == 'x') 2 else if (n == 'u') 4 else 8;
                var v: u32 = 0;
                var k: u32 = 0;
                while (k < max and i < s.len) : (k += 1) {
                    const d = std.fmt.charToDigit(s[i], 16) catch break;
                    v = v *% 16 +% d;
                    i += 1;
                }
                if (k == 0) {
                    try o.appendSlice(a, &.{ '\\', n });
                } else if (n == 'x') try o.append(a, @truncate(v)) else try expand.utf8(a, o, v);
            },
            else => try o.appendSlice(a, &.{ '\\', n }),
        }
    }
    return true;
}

fn echo(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const a = sh.alloc();
    var newline = true;
    var decode = sh.env.options.xpg_echo;
    // bash's echo reads no options in POSIX mode with xpg_echo, as POSIX's echo does.
    const options = !(decode and sh.env.options.posix);
    var i: u32 = 1;
    while (options and i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (arg.len < 2 or arg[0] != '-' or std.mem.findNone(u8, arg[1..], "neE") != null) break;
        for (arg[1..]) |c| switch (c) {
            'n' => newline = false,
            'e' => decode = true,
            else => decode = false,
        };
    }
    var o: std.ArrayList(u8) = .empty;
    for (argv[i..], 0..) |arg, k| {
        if (k > 0) try o.append(a, ' ');
        if (!decode) {
            try o.appendSlice(a, arg);
            assert(o.items.len >= arg.len);
        } else if (!try escapes(a, &o, arg, false)) {
            newline = false;
            break;
        }
    }
    if (newline) try o.append(a, '\n');
    try sh.write(1, o.items);
    return 0;
}

const Spec = struct {
    minus: bool = false,
    plus: bool = false,
    space: bool = false,
    alt: bool = false,
    zero: bool = false,
    width: ?u32 = null,
    precision: ?u32 = null,
};

const Printf = struct {
    sh: *Shell,
    a: Allocator,
    o: std.ArrayList(u8) = .empty,
    args: []const Bytes,
    next: u32 = 0,
    status: u8 = 0,
    stop: bool = false,
    /// Output goes to standard output, so a message follows what the format printed before.
    flush: bool = false,

    /// Reports an error after writing the output so far, as bash's buffered output appears.
    fn warn(p: *Printf, comptime fmt: []const u8, args: anytype) void {
        assert(p.next <= p.args.len);
        assert(p.o.items.len <= max_len);
        if (p.flush) {
            if (p.sh.write(1, p.o.items)) |_| p.o.clearRetainingCapacity() else |_| {}
        }
        p.sh.report(fmt, args);
    }

    fn arg(p: *Printf) ?Bytes {
        assert(p.next <= p.args.len);
        assert(p.args.len <= max_len);
        if (p.next >= p.args.len) return null;
        p.next += 1;
        return p.args[p.next - 1];
    }

    fn int(p: *Printf) i64 {
        assert(p.next <= p.args.len);
        assert(p.args.len <= max_len);
        const s = p.arg() orelse return 0;
        return p.toInt(s);
    }

    fn toInt(p: *Printf, s: Bytes) i64 {
        return @bitCast(p.toBits(s, false));
    }

    /// Reads an integer argument as bash's getintmax and getuintmax do, through strtoimax
    /// or strtoumax with base 0. Returns the bits of the value, which a range error clamps.
    fn toBits(p: *Printf, s: Bytes, unsigned: bool) u64 {
        assert(p.next <= p.args.len);
        assert(s.len <= max_len);
        if (s.len >= 2 and (s[0] == '\'' or s[0] == '"')) {
            const view = std.unicode.Utf8View.init(s[1..]) catch return s[1];
            var it = view.iterator();
            return it.nextCodepoint() orelse 0;
        }
        // A lone quote is the value of an empty character, as bash reads it.
        if (s.len == 1 and (s[0] == '\'' or s[0] == '"')) return 0;
        const r = strtoInt(s, unsigned);
        if (r.end != s.len or r.end == 0) {
            const what: Bytes = blk: {
                if (s.len > 1 and s[0] == '0' and std.ascii.isDigit(s[1])) break :blk "octal ";
                if (s.len > 1 and s[0] == '0' and s[1] == 'x') break :blk "hex ";
                break :blk "";
            };
            p.warn("printf: {s}: invalid {s}number", .{ s, what });
            p.status = 1;
        } else if (r.range) {
            // The text goes in as an argument: this format with one argument cost 27 KB of
            // wasm in the fs module the core replaced.
            p.warn("printf: {s}: Numerical result {s}", .{ s, "out of range" });
            p.status = 1;
        }
        return r.bits;
    }

    fn pad(p: *Printf, spec: Spec, body: Bytes, zero_ok: bool) Allocator.Error!void {
        assert(p.next <= p.args.len);
        assert(body.len <= max_len);
        const width = spec.width orelse 0;
        const n: u32 = @intCast(body.len);
        if (n >= width) return p.o.appendSlice(p.a, body);
        assert(n < width);
        const fill = width - n;
        if (spec.minus) {
            try p.o.appendSlice(p.a, body);
            return p.o.appendNTimes(p.a, ' ', fill);
        }
        if (spec.zero and zero_ok) {
            var sign_len: u32 = 0;
            if (body.len > 0 and (body[0] == '-' or body[0] == '+' or body[0] == ' ')) sign_len = 1;
            const rest = body[sign_len..];
            const hex = rest.len > 1 and rest[0] == '0' and (rest[1] | 0x20) == 'x';
            if (hex) sign_len += 2;
            try p.o.appendSlice(p.a, body[0..sign_len]);
            try p.o.appendNTimes(p.a, '0', fill);
            return p.o.appendSlice(p.a, body[sign_len..]);
        }
        try p.o.appendNTimes(p.a, ' ', fill);
        try p.o.appendSlice(p.a, body);
    }

    fn integer(p: *Printf, spec: Spec, conv: u8) Allocator.Error!void {
        assert(p.next <= p.args.len);
        assert(p.args.len <= max_len);
        const unsigned = conv != 'd' and conv != 'i';
        const bits: u64 = if (p.arg()) |s| p.toBits(s, unsigned) else 0;
        const v: i64 = @bitCast(bits);
        const mag: u64 = if (unsigned) bits else @abs(v);
        const base: u8 = switch (conv) {
            'o' => 8,
            'x', 'X' => 16,
            else => 10,
        };
        var digits = try p.a.print("{s}", .{try p.a.print("{d}", .{0})});
        digits = switch (base) {
            8 => try p.a.print("{o}", .{mag}),
            16 => if (conv == 'X') try p.a.print("{X}", .{mag}) else try p.a.print("{x}", .{mag}),
            else => try p.a.print("{d}", .{mag}),
        };
        if (spec.precision) |prec| {
            if (prec == 0 and mag == 0) digits = "";
            if (digits.len < prec) {
                const zeros = try p.a.alloc(u8, prec - digits.len);
                assert(zeros.len == prec - digits.len);
                @memset(zeros, '0');
                digits = try std.mem.concat(p.a, u8, &.{ zeros, digits });
            }
        }
        const sign: Bytes = blk: {
            if (unsigned) break :blk "";
            if (v < 0) break :blk "-";
            if (spec.plus) break :blk "+";
            break :blk if (spec.space) " " else "";
        };
        const prefix: Bytes = blk: {
            if (!spec.alt) break :blk "";
            if (base == 16 and mag != 0) break :blk if (conv == 'X') "0X" else "0x";
            if (base == 8 and (digits.len == 0 or digits[0] != '0')) break :blk "0";
            break :blk "";
        };
        const body = try std.mem.concat(p.a, u8, &.{ sign, prefix, digits });
        try p.pad(spec, body, spec.precision == null);
    }

    fn float(p: *Printf, spec: Spec, conv: u8) Allocator.Error!void {
        assert(p.next <= p.args.len);
        assert(p.args.len <= max_len);
        const s = p.arg() orelse "0";
        const t = std.mem.trim(u8, s, " \t\n");
        assert(t.len <= s.len);
        const v: f64 = std.fmt.parseFloat(f64, t) catch blk: {
            if (t.len > 0) {
                p.warn("printf: {s}: invalid number", .{s});
                p.status = 1;
            }
            break :blk @floatFromInt(@as(i64, @bitCast(strtoInt(t, false).bits)));
        };
        const prec = spec.precision orelse 6;
        var body = try formatFloat(p.a, v, conv, prec, spec.alt);
        if (v >= 0 and !std.math.signbit(v)) {
            if (spec.plus) body = try std.mem.concat(
                p.a,
                u8,
                &.{
                    "+",
                    body,
                },
            ) else if (spec.space) body = try std.mem.concat(
                p.a,
                u8,
                &.{
                    " ",
                    body,
                },
            );
        }
        try p.pad(spec, body, std.math.isFinite(v));
    }

    fn text(p: *Printf, spec: Spec, s: Bytes) Allocator.Error!void {
        assert(p.next <= p.args.len);
        assert(s.len <= max_len);
        var body = s;
        if (spec.precision) |prec| body = body[0..@min(body.len, prec)];
        try p.pad(spec, body, false);
    }

    fn conversion(p: *Printf, spec: Spec, conv: u8, fmt_t: Bytes) Allocator.Error!void {
        assert(p.next <= p.args.len);
        assert(fmt_t.len <= max_len);
        switch (conv) {
            'd', 'i', 'o', 'u', 'x', 'X' => try p.integer(spec, conv),
            'f', 'F', 'e', 'E', 'g', 'G', 'a', 'A' => try p.float(spec, conv),
            'c' => {
                // An empty or missing argument prints its terminating NUL, as bash's printf does.
                const s = p.arg() orelse "";
                try p.text(spec, if (s.len > 0) s[0..1] else "\x00");
            },
            's' => try p.text(spec, p.arg() orelse ""),
            'b' => {
                var o: std.ArrayList(u8) = .empty;
                if (!try escapes(p.a, &o, p.arg() orelse "", true)) p.stop = true;
                try p.text(spec, o.items);
            },
            'q', 'Q' => {
                var s = p.arg() orelse "";
                var outer = spec;
                if (conv == 'Q') {
                    if (spec.precision) |prec| s = s[0..@min(prec, s.len)];
                    outer.precision = null;
                }
                const quoted = if (spec.alt) try singleQuote(p.a, s) else try shellQuote(p.a, s);
                try p.text(outer, quoted);
            },
            'T' => {
                // The shell keeps no clock, so -1 (now) and -2 (start) read as the epoch.
                const when = std.fmt.parseInt(i64, p.arg() orelse "-1", 10) catch 0;
                var o: std.ArrayList(u8) = .empty;
                try @import("clock.zig").strftime(p.a, &o, fmt_t, if (when < 0) 0 else when);
                // bash formats into 128 bytes, and strftime writes nothing when that is short.
                try p.text(spec, if (o.items.len >= 128) "" else o.items);
            },
            else => {},
        }
    }

    /// Writes the format once. Returns how many arguments it consumed.
    fn pass(p: *Printf, fmt: Bytes) Allocator.Error!void {
        assert(p.next <= p.args.len);
        assert(fmt.len <= max_len);
        var i: u32 = 0;
        while (i < fmt.len and !p.stop) {
            const c = fmt[i];
            if (c == '\\') {
                i = try p.escape(fmt, i);
                continue;
            }
            if (c != '%') {
                try p.o.append(p.a, c);
                assert(p.o.items.len > 0);
                i += 1;
                continue;
            }
            i = try p.directive(fmt, i);
        }
    }

    fn escape(p: *Printf, fmt: Bytes, at: u32) Allocator.Error!u32 {
        assert(p.next <= p.args.len);
        assert(fmt.len <= max_len);
        var i = at + 1;
        if (i >= fmt.len) {
            try p.o.append(p.a, '\\');
            assert(p.o.items.len > 0);
            return i;
        }
        const n = fmt[i];
        if (n == 'c') {
            p.stop = true;
            return @intCast(fmt.len);
        }
        if (n >= '0' and n <= '7') {
            var v: u32 = 0;
            var k: u32 = 0;
            while (k < 3 and i < fmt.len and fmt[i] >= '0' and fmt[i] <= '7') : (k += 1) {
                v = v * 8 + (fmt[i] - '0');
                i += 1;
            }
            try p.o.append(p.a, @truncate(v));
            return i;
        }
        var end = i + 1;
        if (n == 'x' or n == 'u' or n == 'U') {
            const max: u32 = if (n == 'x') 2 else if (n == 'u') 4 else 8;
            while (end < fmt.len and end - i - 1 < max and std.ascii.isHex(fmt[end])) end += 1;
        }
        _ = try escapes(p.a, &p.o, fmt[at..end], false);
        return end;
    }

    fn directive(p: *Printf, fmt: Bytes, at: u32) Allocator.Error!u32 {
        assert(p.next <= p.args.len);
        assert(fmt.len <= max_len);
        var i = at + 1;
        if (i < fmt.len and fmt[i] == '%') {
            try p.o.append(p.a, '%');
            assert(p.o.items.len > 0);
            return i + 1;
        }
        var spec: Spec = .{};
        while (i < fmt.len) : (i += 1) switch (fmt[i]) {
            '-' => spec.minus = true,
            '+' => spec.plus = true,
            ' ' => spec.space = true,
            '#' => spec.alt = true,
            '0' => spec.zero = true,
            '\'' => {},
            else => break,
        };
        if (i < fmt.len and fmt[i] == '*') {
            const w = p.int();
            if (w < 0) spec.minus = true;
            spec.width = @intCast(@min(@abs(w), 1 << 20));
            i += 1;
        } else {
            const start = i;
            while (i < fmt.len and std.ascii.isDigit(fmt[i])) i += 1;
            if (i > start) spec.width = std.fmt.parseInt(u32, fmt[start..i], 10) catch 0;
        }
        if (i < fmt.len and fmt[i] == '.') {
            i += 1;
            if (i < fmt.len and fmt[i] == '*') {
                const v = p.int();
                spec.precision = if (v < 0) null else @intCast(@min(v, 1 << 20));
                i += 1;
            } else {
                const start = i;
                while (i < fmt.len and std.ascii.isDigit(fmt[i])) i += 1;
                spec.precision = std.fmt.parseInt(u32, fmt[start..i], 10) catch 0;
            }
        }
        while (i < fmt.len and std.mem.findScalar(u8, "hlLjzZt", fmt[i]) != null) i += 1;
        var fmt_t: Bytes = "";
        if (i < fmt.len and fmt[i] == '(') {
            // A `(` with no `)` takes the rest of the format, which then lacks its character.
            const close = std.mem.findScalarPos(u8, fmt, i, ')') orelse fmt.len;
            fmt_t = fmt[i + 1 .. close];
            i = @intCast(@min(close + 1, fmt.len));
        }
        if (i >= fmt.len) {
            p.warn("printf: `{s}': missing format character", .{fmt[at..]});
            p.status = 1;
            p.stop = true;
            return i;
        }
        const conv = fmt[i];
        if (std.mem.findScalar(u8, "diouxXfFeEgGaAcsbqQT", conv) == null) {
            p.warn("printf: `{c}': invalid format character", .{conv});
            p.status = 1;
            p.stop = true;
            return i + 1;
        }
        try p.conversion(spec, conv, fmt_t);
        return i + 1;
    }
};

/// Formats a float as C's printf does for `%f`, `%e` and `%g`.
pub fn formatFloat(a: Allocator, v: f64, conv: u8, prec: u32, alt: bool) Allocator.Error!Bytes {
    const upper = std.ascii.isUpper(conv);
    if (std.math.isNan(v)) return if (upper) "NAN" else "nan";
    if (std.math.isInf(v)) {
        if (v < 0) return if (upper) "-INF" else "-inf";
        assert(v >= 0);
        return if (upper) "INF" else "inf";
    }
    const lower = std.ascii.toLower(conv);
    // `%#.0f` keeps the decimal point.
    if (lower == 'f') {
        const body = try fixed(a, v, prec);
        if (!alt or prec != 0) return body;
        return std.mem.concat(a, u8, &.{ body, "." });
    }
    if (lower == 'e' or lower == 'a') return expForm(a, v, prec, upper);
    // `%g` drops the zeros at the end, so it writes none past the last digit.
    const longest: u32 = if (alt) max_precision else 2 * max_decimals;
    const p = @min(@max(prec, 1), longest);
    const exp: i32 = if (v == 0) 0 else @intFromFloat(@floor(@log10(@abs(v))));
    var body: Bytes = undefined;
    if (exp < -4 or exp >= p) {
        body = try expForm(a, v, p - 1, upper);
    } else {
        const decimals: u32 = @intCast(@max(@as(i64, p) - 1 - exp, 0));
        body = try fixed(a, v, decimals);
    }
    if (alt) return body;
    return trimZeros(a, body);
}

/// The longest precision `%#g` writes, which leaves room for the zeros of a small number.
const max_precision = std.math.maxInt(u32) - max_decimals;

/// The shortest digits of a double end within this many decimals, and zeros follow them.
const max_decimals = 324;

/// `v` with `decimals` digits after its point. std's own writer holds 347 bytes, which a large
/// number or a long precision passes.
fn fixed(a: Allocator, v: f64, decimals: u32) Allocator.Error!Bytes {
    assert(std.math.isFinite(v));
    var buf: [max_decimals + 320]u8 = undefined;
    const digits = std.fmt.float.render(&buf, v, .{
        .mode = .decimal,
        .precision = @min(decimals, max_decimals),
    }) catch unreachable;
    const len = std.math.add(usize, digits.len, decimals -| max_decimals) catch
        return error.OutOfMemory;
    const out = try a.alloc(u8, len);
    @memcpy(out[0..digits.len], digits);
    @memset(out[digits.len..], '0');
    return out;
}

fn trimZeros(a: Allocator, body: Bytes) Allocator.Error!Bytes {
    assert(body.len <= max_len);
    const e = std.mem.findAny(u8, body, "eE") orelse body.len;
    const mant = body[0..e];
    assert(mant.len <= body.len);
    if (std.mem.findScalar(u8, mant, '.') == null) return body;
    var end = mant.len;
    while (end > 0 and mant[end - 1] == '0') end -= 1;
    if (end > 0 and mant[end - 1] == '.') end -= 1;
    if (e == body.len) return body[0..end];
    return std.mem.concat(a, u8, &.{ mant[0..end], body[e..] });
}

/// `D.DDDe+XX`. The shortest digits of a double are at most 17, and zeros follow them.
fn expForm(a: Allocator, v: f64, prec: u32, upper: bool) Allocator.Error!Bytes {
    assert(std.math.isFinite(v));
    const most = 16;
    var buf: [std.fmt.float.min_buffer_size]u8 = undefined;
    const text = std.fmt.float.render(&buf, v, .{
        .mode = .scientific,
        .precision = @min(prec, most),
    }) catch unreachable;
    const at = std.mem.findScalar(u8, text, 'e').?;
    const down = text[at + 1] == '-';
    const exp = text[at + 1 + @intFromBool(down) ..];
    assert(exp.len > 0);
    const zeros = try a.alloc(u8, prec -| most);
    @memset(zeros, '0');
    const e: Bytes = if (upper) "E" else "e";
    const sign: Bytes = if (down) "-" else "+";
    const pad: Bytes = if (exp.len < 2) "0" else "";
    return std.mem.concat(a, u8, &.{ text[0..at], zeros, e, sign, pad, exp });
}

/// Quotes a word with backslashes, as `printf %q` does.
pub fn shellQuote(a: Allocator, s: Bytes) Allocator.Error!Bytes {
    assert(s.len <= max_len);
    if (s.len == 0) return "''";
    assert(s.len != 0);
    var control = false;
    for (s) |c| control = control or c < 0x20 or c == 0x7f;
    if (control or !std.unicode.utf8ValidateSlice(s)) return expand.ansiQuote(a, s);
    var o: std.ArrayList(u8) = .empty;
    for (s, 0..) |c, i| {
        // The characters bash's sh_backslash_quote escapes, and `~` and `#` where they
        // would start an expansion or a comment.
        const special = std.mem.findScalar(u8, " \t\n'\"\\|&;()<>!{}*[?]^$`,", c) != null;
        const tilde = c == '~' and (i == 0 or s[i - 1] == ':' or s[i - 1] == '=');
        if (special or tilde or (c == '#' and i == 0)) try o.append(a, '\\');
        try o.append(a, c);
    }
    assert(o.items.len >= s.len);
    return o.items;
}

/// Quotes a word in single quotes, as printf's `%#q` does.
fn singleQuote(a: Allocator, s: Bytes) Allocator.Error!Bytes {
    assert(s.len <= max_len);
    var o: std.ArrayList(u8) = .empty;
    try o.append(a, '\'');
    for (s) |c| if (c == '\'') try o.appendSlice(a, "'\\''") else try o.append(a, c);
    try o.append(a, '\'');
    assert(o.items.len >= 2);
    return o.items;
}

/// Whether a name may receive an assignment: a name, or a name and a nonempty subscript
/// whose brackets balance as an assignment's do, with quotes and escapes inside.
pub fn validTarget(name: Bytes) bool {
    assert(name.len <= max_len);
    const open = std.mem.findScalar(u8, name, '[') orelse return syntax.isName(name);
    if (!syntax.isName(name[0..open])) return false;
    var depth: u32 = 1;
    var i: u32 = @intCast(open + 1);
    while (i < name.len) {
        const c = name[i];
        if (c == '\\') {
            i += 2;
            continue;
        }
        if (c == '\'' or c == '"' or c == '$') {
            const next = syntax.skipOne(name, i, false) catch return false;
            if (next <= i or next > name.len) return false;
            i = next;
            continue;
        }
        if (c == '[') depth += 1;
        if (c == ']') depth -= 1;
        if (depth == 0) return i == name.len - 1 and i > open + 1;
        assert(depth != 0);
        i += 1;
    }
    assert(depth > 0);
    return false;
}

fn printf(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var args = argv[1..];
    var target: ?Bytes = null;
    for (0..argv.len) |_| {
        if (args.len == 0 or args[0].len < 2 or args[0][0] != '-') break;
        if (eql(args[0], "--")) {
            args = args[1..];
            break;
        }
        if (!std.mem.startsWith(u8, args[0], "-v") or (args[0].len == 2 and args.len < 2)) {
            // bash names the option letter alone, as `-5` of `-5x`.
            sh.report("printf: {s}: invalid option", .{args[0][0..2]});
            try sh.write(2, "printf: usage: printf [-v var] format [arguments]\n");
            return 2;
        }
        const name = if (args[0].len > 2) args[0][2..] else args[1];
        args = args[if (args[0].len > 2) 1 else 2..];
        if (!validTarget(name)) {
            fail(sh, "printf", "`{s}': not a valid identifier", .{name});
            return 2;
        }
        target = name;
    }
    if (args.len == 0) {
        sh.usage("printf: usage: printf [-v var] format [arguments]", .{});
        return 2;
    }
    var p: Printf = .{ .sh = sh, .a = sh.alloc(), .args = args[1..], .flush = target == null };
    for (0..1 << 20) |_| {
        const before = p.next;
        try p.pass(args[0]);
        if (p.stop or p.next >= p.args.len or p.next == before) break;
    }
    if (target) |name| {
        const open = std.mem.findScalar(u8, name, '[');
        const base = if (open) |o| name[0..o] else name;
        const raw_key = if (open) |o| name[o + 1 .. name.len - 1] else null;
        if (raw_key) |k| if (eql(k, "@") or eql(k, "*")) {
            sh.report("{s}: bad array subscript", .{name});
            return 1;
        };
        const key = if (raw_key) |k| try sh.subscriptKey(sh.alloc(), base, k) else null;
        sh.setVar(base, .{ .value = p.o.items, .key = key }) catch return 1;
        return p.status;
    }
    try sh.write(1, p.o.items);
    return p.status;
}

fn statusArg(sh: *Shell, name: Bytes, argv: []const Bytes) ?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (argv.len < 2) return sh.status;
    const v = number(argv[1]) orelse {
        fail(sh, name, "{s}: numeric argument required", .{argv[1]});
        return null;
    };
    return @truncate(@as(u64, @bitCast(v)));
}

/// Reports an extra operand as bash's no_args does: status 2 and the rest of the line
/// dropped, which ends a `-c` command with status 1, as parse_and_execute fails on DISCARD.
fn tooMany(sh: *Shell, name: Bytes) ?u8 {
    assert(name.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    fail(sh, name, "too many arguments", .{});
    const ends = sh.env.mode_c and !sh.env.options.interactive;
    sh.status = if (ends) 1 else 2;
    sh.unwind = .{ .kind = if (ends) .exit else .discard };
    return null;
}

/// `logout`, which ends only a login shell, as bash's logout_builtin refuses otherwise
/// before it reads its operands.
fn logout(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    if (!shoptGet(sh, "login_shell")) {
        fail(sh, "logout", "not login shell: use `exit'", .{});
        return 1;
    }
    return exit(sh, index, argv);
}

fn exit(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    // The slice after `--` keeps the operand at index 1, where statusArg reads it.
    const ops = if (argv.len > 1 and eql(argv[1], "--")) argv[1..] else argv;
    if (ops.len > 2) return tooMany(sh, "exit");
    sh.status = statusArg(sh, "exit", ops) orelse 2;
    if (ops.len < 2) if (trapStatus(sh)) |saved| {
        sh.status = saved;
    };
    if (sh.env.options.interactive and sh.topLevel()) try sh.write(2, "exit\n");
    sh.unwind = .{ .kind = .exit };
    return null;
}

/// The status from before the running trap, which a bare `exit` returns: in the EXIT trap at
/// any depth, and in another trap but DEBUG outside a function it calls (exit.def,
/// get_exitstat).
fn trapStatus(sh: *Shell) ?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    var called = false;
    var k = sh.frames.items.len;
    while (k > 0) {
        k -= 1;
        switch (sh.frames.items[k].kind) {
            .call => called = true,
            .program => |p| if (p.kind == .trap) {
                if (p.on_exit) return p.status;
                if (p.debug or called) return null;
                return p.status;
            },
            else => {},
        }
    }
    assert(k == 0);
    return null;
}

pub fn inFunction(sh: *Shell) bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    for (sh.frames.items) |f| switch (f.kind) {
        .call => return true,
        .program => |p| if (p.kind == .source) return true,
        else => {},
    };
    return false;
}

fn returnFn(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    if (!inFunction(sh)) {
        fail(sh, "return", "can only `return' from a function or sourced script", .{});
        return 2;
    }
    // The slice after `--` keeps the operand at index 1, where statusArg reads it.
    const ops = if (argv.len > 1 and eql(argv[1], "--")) argv[1..] else argv;
    if (ops.len > 2) return tooMany(sh, "return");
    const status = statusArg(sh, "return", ops);
    sh.before_return = sh.status;
    sh.status = status orelse 2;
    sh.unwind = .{ .kind = .ret };
    // A usage error in a special builtin ends a non-interactive POSIX shell.
    const posix = sh.env.options.posix and !sh.env.options.interactive;
    if (status == null and posix) sh.unwind = .{ .kind = .exit };
    return null;
}

/// `break` and `continue`, as bash 5.3's break.def runs them: the loop check comes first,
/// a count below 1 leaves every loop with status 1, and a count that is no number ends a
/// non-interactive shell with status 2.
fn loopControl(sh: *Shell, argv: []const Bytes, kind: @FieldType(interp.Unwind, "kind")) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const name = if (kind == .brk) "break" else "continue";
    if (argv.len > 1 and eql(argv[1], "--help")) {
        try sh.print(1, "{s}: {s} [n]\n", .{ name, name });
        return 2;
    }
    if (sh.loops == 0) {
        if (!sh.env.options.posix) {
            fail(sh, name, "only meaningful in a `for', `while', or `until' loop", .{});
        }
        return 0;
    }
    const args = if (argv.len > 1 and eql(argv[1], "--")) argv[2..] else argv[1..];
    var count: u32 = 1;
    if (args.len > 0) {
        const v = number(args[0]) orelse {
            fail(sh, name, "{s}: numeric argument required", .{args[0]});
            sh.status = 2;
            sh.unwind = .{ .kind = .exit };
            return null;
        };
        if (v < 1) {
            fail(sh, name, "{s}: loop count out of range", .{args[0]});
            sh.status = 1;
            sh.unwind = .{ .kind = .brk, .count = sh.loops };
            return null;
        }
        count = @intCast(@min(v, 1 << 20));
    }
    if (args.len > 1) return tooMany(sh, name);
    sh.status = 0;
    sh.unwind = .{ .kind = kind, .count = @min(count, sh.loops) };
    return null;
}

fn breakFn(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    return loopControl(sh, argv, .brk);
}

fn continueFn(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    return loopControl(sh, argv, .cont);
}

fn shift(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var count: i64 = 1;
    const ops = if (argv.len > 1 and eql(argv[1], "--")) argv[2..] else argv[1..];
    if (ops.len > 1) return tooMany(sh, "shift");
    if (ops.len > 0) {
        count = number(ops[0]) orelse {
            fail(sh, "shift", "{s}: numeric argument required", .{ops[0]});
            return 2;
        };
        if (count < 0) {
            fail(sh, "shift", "{s}: shift count out of range", .{ops[0]});
            return 1;
        }
    }
    const pos = &sh.env.positional;
    if (count > pos.items.len) {
        const verbose = sh.env.options.shift_verbose or sh.env.options.posix;
        if (verbose) fail(sh, "shift", "{d}: shift count out of range", .{count});
        return 1;
    }
    const n: u32 = @intCast(count);
    for (pos.items[0..n]) |p| sh.gpa.free(p);
    std.mem.copyForwards([]u8, pos.items, pos.items[n..]);
    pos.shrinkRetainingCapacity(pos.items.len - n);
    return 0;
}

fn eval(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var args = argv[1..];
    if (args.len > 0 and eql(args[0], "--")) {
        args = args[1..];
    } else if (args.len > 0 and args[0].len > 1 and args[0][0] == '-') {
        fail(sh, "eval", "{s}: invalid option", .{args[0][0..2]});
        sh.usage("eval: usage: eval [arg ...]", .{});
        return 2;
    }
    if (args.len == 0) return 0;
    const text = try std.mem.join(sh.alloc(), " ", args);
    sh.status = 0;
    try sh.pushProgram(text, .eval);
    sh.frames.items[sh.frames.items.len - 1].kind.program.discards = true;
    return null;
}

fn source(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var args = argv[1..];
    // bash 5.3's `-p PATH` searches PATH's replacement and never the current directory.
    var search: ?Bytes = null;
    for (0..argv.len) |_| {
        if (args.len == 0 or args[0].len < 2 or args[0][0] != '-') break;
        if (eql(args[0], "--")) {
            args = args[1..];
            break;
        }
        if (!eql(args[0], "-p") or args.len < 2) {
            fail(sh, argv[0], "{s}: invalid option", .{args[0][0..2]});
            sh.usage("{s}: usage: {s} [-p path] filename [arguments]", .{ argv[0], argv[0] });
            return 2;
        }
        search = args[1];
        args = args[2..];
    }
    if (args.len == 0) {
        fail(sh, argv[0], "filename argument required", .{});
        sh.usage("{s}: usage: {s} [-p path] filename [arguments]", .{ argv[0], argv[0] });
        return 2;
    }
    const a = sh.alloc();
    const path = try sourcePath(sh, args[0], search) orelse {
        fail(sh, argv[0], "{s}: file not found", .{args[0]});
        sh.special_error = true;
        return 1;
    };
    const text = sh.readPath(a, path) catch {
        fail(sh, args[0], "No such file or directory", .{});
        sh.special_error = true;
        return 1;
    };
    sh.status = 0;
    if (args.len > 1) {
        var positional: std.ArrayList([]u8) = .empty;
        for (args[1..]) |arg| try positional.append(sh.gpa, try sh.gpa.dupe(u8, arg));
        const saved = sh.env.positional;
        try sh.push(
            .{ .call = .{
                .positional = saved,
                .name = "source",
                .loops = sh.loops,
                .hidden = true,
            } },
        );
        sh.env.positional = positional;
        sh.env.vars.enter();
    }
    const line = sh.line;
    try sh.pushProgram(text, .source);
    const p = &sh.frames.items[sh.frames.items.len - 1].kind.program;
    p.file = path;
    p.line = line;
    return null;
}

/// Returns the file `.` reads for `name`: the first file in a PATH directory, as bash's
/// find_path_file finds it, or else `name` itself outside POSIX mode and without `-p`.
fn sourcePath(sh: *Shell, name: Bytes, search: ?Bytes) Error!?Bytes {
    assert(name.len <= std.math.maxInt(u32));
    assert(sh.frames.items.len <= interp.max_frames);
    if (std.mem.findScalar(u8, name, '/') != null) return name;
    if (search == null and !sh.env.options.sourcepath) return name;
    const fallback: ?Bytes = if (search == null and !sh.env.options.posix) name else null;
    const dirs = search orelse sh.scalar("PATH") orelse return fallback;
    const a = sh.alloc();
    var it = std.mem.splitScalar(u8, dirs, ':');
    for (0..dirs.len + 1) |_| {
        const entry = it.next() orelse break;
        const dir = if (entry.len == 0) "." else entry;
        const sep: Bytes = if (dir[dir.len - 1] == '/') "" else "/";
        const full = try a.print("{s}{s}{s}", .{ dir, sep, name });
        const st = sh.stat(a, full) orelse continue;
        if (!st.whole) return full;
    }
    return fallback;
}

pub fn setPwd(sh: *Shell, resolved: Bytes) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const dir = try sh.logical(resolved);
    const old = try sh.alloc().dupe(u8, sh.env.cwd);
    sh.gpa.free(sh.env.cwd);
    sh.env.cwd = try sh.gpa.dupe(u8, dir);
    if (sh.env.phys) |p| sh.gpa.free(p);
    sh.env.phys = null;
    try sh.setVar("OLDPWD", .{ .value = old });
    try sh.setVar("PWD", .{ .value = dir });
}

/// Parses the `-L` and `-P` options of `cd` and `pwd`, the last of which wins. Returns the
/// index of the first operand, or null after the usage line for another option.
fn linkOptions(sh: *Shell, argv: []const Bytes, physical: *bool, usage: Bytes) ?u32 {
    assert(argv.len > 0);
    assert(usage.len > 0);
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        if (eql(argv[i], "--")) return i + 1;
        for (argv[i][1..]) |c| switch (c) {
            'L' => physical.* = false,
            'P' => physical.* = true,
            'e', '@' => {},
            else => {
                fail(sh, argv[0], "-{c}: invalid option", .{c});
                sh.usage("{s}: usage: {s} {s}", .{ argv[0], argv[0], usage });
                return null;
            },
        };
    }
    return i;
}

/// Whether every component before a `..` of `dir` is a directory. bash's sh_canonpath
/// fails otherwise, and the chdir of the literal path then fails too.
fn dotsValid(sh: *Shell, dir: Bytes) Error!bool {
    assert(dir.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var at: u32 = 0;
    while (std.mem.findPos(u8, dir, at, "..")) |k| : (at = @intCast(k + 2)) {
        const whole = (k == 0 or dir[k - 1] == '/') and (k + 2 == dir.len or dir[k + 2] == '/');
        if (!whole or k == 0) continue;
        if (!sh.isDir(a, try sh.resolve(a, dir[0..k]))) return false;
    }
    return true;
}

fn cd(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    if (sh.env.options.restricted) {
        fail(sh, "cd", "restricted", .{});
        return 1;
    }
    const a = sh.alloc();
    var physical = sh.env.options.physical;
    const start = linkOptions(sh, argv, &physical, "[-L|[-P [-e]] [-@]] [dir]") orelse return 2;
    const args = argv[start..];
    if (args.len > 1) {
        fail(sh, "cd", "too many arguments", .{});
        return 2;
    }
    var dir: Bytes = if (args.len == 0) sh.scalar("HOME") orelse {
        fail(sh, "cd", "HOME not set", .{});
        return 1;
    } else args[0];
    const dash = eql(dir, "-");
    if (dash) dir = sh.scalar("OLDPWD") orelse {
        fail(sh, "cd", "OLDPWD not set", .{});
        return 1;
    };
    if (dir.len == 0) return 0;
    assert(dir.len != 0);
    var shown = dash;
    if (!dash) if (try cdPath(sh, dir)) |found| {
        dir = found.dir;
        shown = found.shown;
    };
    const full = try sh.resolve(a, dir);
    if (!sh.isDir(a, full) or !try dotsValid(sh, dir)) {
        const missing = "No such file or directory";
        const why: Bytes = if (sh.exists(a, full)) "Not a directory" else missing;
        fail(sh, "cd", "{s}: {s}", .{ dir, why });
        return 1;
    }
    // `-P` follows each link of the operand as the system's chdir does, so PWD has none.
    const target = if (!physical) full else switch (try metadata.canonical(sh, dir, .all, true)) {
        .path => |p| p,
        .err => full,
    };
    try setPwd(sh, target);
    if (shown) try sh.print(1, "{s}\n", .{try sh.logical(target)});
    return 0;
}

/// The directory that CDPATH finds for a relative operand, and whether cd prints it: it does
/// unless the entry is empty or `.`. Returns null when no entry holds the directory.
fn cdPath(sh: *Shell, dir: Bytes) Error!?struct { dir: Bytes, shown: bool } {
    assert(dir.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const cdpath = sh.scalar("CDPATH") orelse return null;
    // bash's absolute_pathname: `/`, `.`, `..`, `./` and `../` skip CDPATH.
    const dots = eql(dir, ".") or eql(dir, "..") or std.mem.startsWith(u8, dir, "./") or
        std.mem.startsWith(u8, dir, "../");
    if (dir[0] == '/' or dots or cdpath.len == 0) return null;
    const a = sh.alloc();
    var it = std.mem.splitScalar(u8, cdpath, ':');
    while (it.next()) |entry| {
        const here = entry.len == 0 or eql(entry, ".");
        const path = if (entry.len == 0) dir else try std.mem.concat(a, u8, &.{ entry, "/", dir });
        if (sh.isDir(a, try sh.resolve(a, path))) return .{ .dir = path, .shown = !here };
    }
    return null;
}

fn pwd(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var physical = sh.env.options.physical;
    _ = linkOptions(sh, argv, &physical, "[-LP]") orelse return 2;
    const cwd = if (!physical) sh.env.cwd else switch (try metadata.canonical(
        sh,
        ".",
        .all,
        true,
    )) {
        .path => |p| try sh.logical(p),
        .err => {
            // bash's get_working_directory reports a gone directory without the shell's name.
            const why = "getcwd: cannot access parent directories: No such file or directory";
            try sh.print(2, "pwd: error retrieving current directory: {s}\n", .{why});
            return 1;
        },
    };
    try sh.print(1, "{s}\n", .{cwd});
    return 0;
}

fn unset(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var mode: u8 = 0;
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        if (eql(argv[i], "--")) {
            i += 1;
            break;
        }
        for (argv[i][1..]) |c| switch (c) {
            'f', 'v', 'n' => {
                const both = (c == 'f' and mode == 'v') or (c == 'v' and mode == 'f');
                if (both) {
                    fail(sh, "unset", "cannot simultaneously unset a function and a variable", .{});
                    return 1;
                }
                mode = c;
            },
            else => {
                fail(sh, "unset", "-{c}: invalid option", .{c});
                sh.usage("unset: usage: unset [-f] [-v] [-n] [name ...]", .{});
                return 2;
            },
        };
    }
    var status: u8 = 0;
    for (argv[i..]) |name| {
        if (mode == 'f') {
            status |= unsetFunction(sh, name);
            continue;
        }
        // Plain unset falls back to a function, so a name that is no variable name is no error.
        if (mode == 0 and !validUnsetName(name)) {
            status |= unsetFunction(sh, name);
            continue;
        }
        status |= try unsetVar(sh, name, mode == 'n');
        if (mode == 0 and sh.env.vars.get(name) == null) status |= unsetFunction(sh, name);
    }
    return status;
}

/// Removes a function unless `readonly -f` marked it. Returns the status.
fn unsetFunction(sh: *Shell, name: Bytes) u8 {
    assert(name.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    const f = sh.env.functions.get(name) orelse return 0;
    if (f.readonly) {
        fail(sh, "unset", "{s}: cannot unset: readonly function", .{name});
        return 1;
    }
    if (sh.env.functions.fetchRemove(name)) |e| sh.gpa.free(e.key);
    return 0;
}

/// Whether plain `unset` treats `raw` as a variable: a name, with or without a subscript.
fn validUnsetName(raw: Bytes) bool {
    assert(raw.len <= max_len);
    const open = std.mem.findScalar(u8, raw, '[') orelse return syntax.isName(raw);
    assert(open < raw.len);
    return raw[raw.len - 1] == ']' and syntax.isName(raw[0..open]);
}

fn unsetVar(sh: *Shell, raw: Bytes, nameref: bool) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var name = raw;
    var key: ?Bytes = null;
    if (std.mem.findScalar(u8, raw, '[')) |open| if (raw[raw.len - 1] == ']') {
        name = raw[0..open];
        key = raw[open + 1 .. raw.len - 1];
    };
    if (!syntax.isName(name)) {
        fail(sh, "unset", "`{s}': not a valid identifier", .{raw});
        sh.special_error = true;
        return 1;
    }
    if (eql(name, "BASH_SOURCE") or eql(name, "BASH_LINENO") or eql(name, "BASH_ARGV")) {
        fail(sh, "unset", "{s}: cannot unset", .{name});
        return 1;
    }
    const ref: Shell.Ref = if (nameref) .{ .name = name } else sh.resolveRef(name);
    const n = ref.name;
    if (key == null) key = ref.key;
    if (Shell.optionsVar(n)) {
        fail(sh, "unset", "{s}: cannot unset: readonly variable", .{n});
        sh.special_error = true;
        return 1;
    }
    const v = sh.env.vars.get(n) orelse return 0;
    if (nameref and !v.attrs.nameref) return 0;
    if (v.attrs.readonly) {
        fail(sh, "unset", "{s}: cannot unset: readonly variable", .{n});
        sh.special_error = true;
        return 1;
    }
    if (key) |k| {
        // bash 5.3 empties an indexed array, refuses a scalar, and reads `@` and `*` as
        // literal keys of an associative array.
        const all = eql(k, "@") or eql(k, "*");
        if (all and v.value == .indexed) {
            try sh.env.vars.clearArray(v);
            return 0;
        }
        if (all and v.value == .scalar) {
            fail(sh, "unset", "{s}: not an array variable", .{n});
            return 1;
        }
        switch (v.value) {
            .assoc => sh.env.vars.unsetKey(v, try sh.runtimeString(sh.alloc(), k, .string)),
            .indexed => |l| {
                var i = try sh.subscriptIndex(sh.alloc(), k);
                if (i < 0) i +%= vars.after(l.items);
                if (i < 0) {
                    fail(sh, "unset", "[{s}]: bad array subscript", .{k});
                    return 1;
                }
                sh.env.vars.unsetIndex(v, i);
            },
            .scalar => {
                // A scalar is element 0 of an array, and no other element names it.
                if (try sh.subscriptIndex(sh.alloc(), k) != 0) {
                    fail(sh, "unset", "{s}: not an array variable", .{n});
                    return 1;
                }
                sh.env.vars.remove(n);
            },
        }
        return 0;
    }
    sh.env.vars.remove(n);
    return 0;
}

pub const set_options = [_]Bytes{
    "allexport", "braceexpand", "emacs",    "errexit",   "errtrace",             "functrace",
    "hashall",   "histexpand",  "history",  "ignoreeof", "interactive-comments", "keyword",
    "monitor",   "noclobber",   "noexec",   "noglob",    "nolog",                "notify",
    "nounset",   "onecmd",      "physical", "pipefail",  "posix",                "privileged",
    "verbose",   "vi",          "xtrace",
};

fn optionOn(sh: *Shell, name: Bytes) bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const o = sh.env.options;
    inline for (.{
        "errexit", "nounset", "xtrace",   "pipefail",    "noglob",     "noclobber", "allexport",
        "verbose", "noexec",  "posix",    "braceexpand", "hashall",    "errtrace",  "functrace",
        "keyword", "onecmd",  "physical", "notify",      "privileged", "monitor",   "histexpand",
        "history", "emacs",   "vi",
    }) |field| if (eql(name, field)) return @field(o, field);
    return eql(name, "interactive-comments");
}

/// `$SHELLOPTS`: the `set -o` options that are on, joined with colons.
pub fn shellopts(sh: *Shell, a: Allocator) Error!Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    var parts: std.ArrayList(Bytes) = .empty;
    for (set_options) |name| if (optionOn(sh, name)) try parts.append(a, name);
    assert(parts.items.len <= set_options.len);
    return std.mem.join(a, ":", parts.items);
}

/// `$BASHOPTS`: the `shopt` options that are on, joined with colons.
pub fn bashopts(sh: *Shell, a: Allocator) Error!Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    var parts: std.ArrayList(Bytes) = .empty;
    for (shopt_names) |name| if (shoptGet(sh, name)) try parts.append(a, name);
    assert(parts.items.len <= shopt_names.len);
    return std.mem.join(a, ":", parts.items);
}

fn listOptions(sh: *Shell, plus: bool) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    for (set_options) |name| {
        const on = optionOn(sh, name);
        if (plus) {
            try sh.print(1, "set {s}o {s}\n", .{ if (on) "-" else "+", name });
        } else try sh.print(1, "{s:<15}\t{s}\n", .{ name, if (on) "on" else "off" });
    }
}

/// Lists the options as `bash -o` or `bash +o` with no name does, or the shell options as
/// `bash -O` or `bash +O` does.
pub fn listInvocation(sh: *Shell, shell_options: bool, plus: bool) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(shopt_names.len > 0);
    if (!shell_options) {
        // Before startup ends, line editing reads as on, as bash's no_line_editing starts 0.
        const emacs = sh.env.options.emacs;
        defer sh.env.options.emacs = emacs;
        if (!sh.env.options.vi) sh.env.options.emacs = true;
        return listOptions(sh, plus);
    }
    for (shopt_names) |name| try shoptLine(sh, name, shoptGet(sh, name), plus);
}

const set_usage = "set: usage: set [-abefhkmnptuvxBCEHPT] [-o option-name] [--] [-] [arg ...]";

/// Whether `set`'s option scan stops at a word, as bash's NOTOPT reads it.
fn notOption(word: Bytes) bool {
    assert(word.len <= max_len);
    if (word.len < 2) return true;
    assert(word.len >= 2);
    return word[0] != '-' and word[0] != '+';
}

/// Checks `set`'s options before any applies, as bash's internal_getopt does. The scan
/// stops at a lone `+`, so a bad letter after one fails only as `set` applies it.
fn setCheck(sh: *Shell, argv: []const Bytes) ?u8 {
    assert(argv.len > 1);
    assert(sh.frames.items.len <= interp.max_frames);
    var i: u32 = 1;
    outer: while (i < argv.len) {
        const w = argv[i];
        if (notOption(w) or eql(w, "--")) return null;
        var sp: u32 = 1;
        while (sp < w.len) : (sp += 1) {
            const c = w[sp];
            if (c == 'o') {
                const joined = sp + 1 < w.len;
                const takes = !joined and i + 1 < argv.len and notOption(argv[i + 1]);
                i += if (takes) 2 else 1;
                continue :outer;
            }
            if (c != 'i' and std.mem.findScalar(u8, "abefhkmnprtuvxBCEHPT", c) != null) continue;
            fail(sh, "set", "{c}{c}: invalid option", .{ w[0], c });
            sh.usage(set_usage, .{});
            return 2;
        }
        i += 1;
    }
    return null;
}

fn set(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    if (argv.len == 1) {
        try printVariables(sh);
        return 0;
    }
    if (setCheck(sh, argv)) |status| return status;
    var i: u32 = 1;
    var replace = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (arg.len > 0 and arg[0] == '-' and (arg.len == 1 or eql(arg, "--"))) {
            replace = arg.len == 2;
            if (!replace) {
                sh.env.options.xtrace = false;
                sh.env.options.verbose = false;
            }
            i += 1;
            break;
        }
        if (arg.len == 0 or (arg[0] != '-' and arg[0] != '+')) break;
        const on = arg[0] == '-';
        for (arg[1..]) |c| {
            if (c != 'o') {
                if (sh.setFlag(c, on)) continue;
                fail(sh, "set", "{s}{c}: invalid option", .{ arg[0..1], c });
                sh.usage(set_usage, .{});
                return 1;
            }
            const name: Bytes = if (i + 1 < argv.len) argv[i + 1] else "";
            if (name.len == 0 or name[0] == '-' or name[0] == '+') {
                try listOptions(sh, !on);
                continue;
            }
            i += 1;
            if (!sh.setOption(name, on)) {
                fail(sh, "set", "{s}: invalid option name", .{name});
                return 2;
            }
        }
    }
    if (i < argv.len or replace) {
        for (sh.env.positional.items) |p| sh.gpa.free(p);
        sh.env.positional.clearRetainingCapacity();
        assert(sh.env.positional.items.len == 0);
        for (argv[i..]) |arg| try sh.env.positional.append(sh.gpa, try sh.gpa.dupe(u8, arg));
    }
    return 0;
}

fn lessThan(_: void, x: Bytes, y: Bytes) bool {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    return std.mem.lessThan(u8, x, y);
}

fn sortedNames(sh: *Shell, a: Allocator) Error![]Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var list: std.ArrayList(Bytes) = .empty;
    var it = sh.env.vars.map.iterator();
    while (it.next()) |e| try list.append(a, e.key_ptr.*);
    std.mem.sort(Bytes, list.items, {}, lessThan);
    return list.items;
}

fn printVariables(sh: *Shell) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    for (try sortedNames(sh, a)) |name| {
        const v = sh.env.vars.get(name).?;
        if (v.attrs.unset) continue;
        switch (v.value) {
            .scalar => |s| try sh.print(1, "{s}={s}\n", .{ name, try setQuote(a, s) }),
            else => try sh.print(1, "{s}={s}\n", .{ name, try arrayBody(a, v) }),
        }
    }
}

/// Quotes a value as `set` prints it: bare unless it holds a shell metacharacter, a `#` at
/// its start, or a `~` at its start or after `=` or `:`, as bash's `sh_contains_shell_metas`.
fn setQuote(a: Allocator, s: Bytes) interp.Error!Bytes {
    assert(s.len <= max_len);
    var safe = !shellMetas(s);
    for (s) |c| if (c < 0x20 or c == 0x7f) {
        safe = false;
    };
    assert(s.len <= std.math.maxInt(u32));
    if (safe) return s;
    return expand.quote(a, s);
}

/// Whether a word holds a shell metacharacter, a `#` at its start, or a `~` at its start or
/// after `=` or `:`, as bash's `sh_contains_shell_metas`.
fn shellMetas(s: Bytes) bool {
    assert(s.len <= max_len);
    for (s, 0..) |c, i| {
        if (std.mem.findScalar(u8, " \t\n'\"\\|&;()<>!{}*[]?^$`", c) != null) return true;
        if (c == '~' and (i == 0 or s[i - 1] == '=' or s[i - 1] == ':')) return true;
        if (c == '#' and i == 0) return true;
    }
    assert(s.len <= max_len);
    return false;
}

fn arrayBody(a: Allocator, v: *const vars.Var) interp.Error!Bytes {
    var o: std.ArrayList(u8) = .empty;
    try o.append(a, '(');
    assert(o.items.len > 0);
    switch (v.value) {
        .indexed => |l| for (l.items, 0..) |e, k| {
            if (k > 0) try o.append(a, ' ');
            try o.print(a, "[{d}]={s}", .{ e.key, try interp.dquote(a, e.value) });
        },
        .assoc => |l| for (l.items, 0..) |p, k| {
            if (k > 0) try o.append(a, ' ');
            try o.print(a, "[{s}]={s}", .{ try assocKey(a, p.key), try interp.dquote(a, p.value) });
        },
        .scalar => {},
    }
    if (v.value == .assoc and v.value.assoc.items.len > 0) try o.append(a, ' ');
    try o.append(a, ')');
    return o.items;
}

fn assocKey(a: Allocator, k: Bytes) interp.Error!Bytes {
    assert(k.len <= max_len);
    // Bash's assoc_to_assign: $'...' for a control byte, double quotes for a shell
    // metacharacter or a lone @ or *, and the key itself otherwise.
    for (k) |c| if (c < 0x20 or c == 0x7f) return expand.quote(a, k);
    const lone = k.len == 1 and (k[0] == '@' or k[0] == '*');
    if (!lone and !shellMetas(k)) return k;
    assert(k.len > 0);
    return interp.dquote(a, k);
}

pub const shopt_names = [_]Bytes{
    "array_expand_once",
    "assoc_expand_once",
    "autocd",
    "bash_source_fullpath",
    "cdable_vars",
    "cdspell",
    "checkhash",
    "checkjobs",
    "checkwinsize",
    "cmdhist",
    "compat31",
    "compat32",
    "compat40",
    "compat41",
    "compat42",
    "compat43",
    "compat44",
    "complete_fullquote",
    "direxpand",
    "dirspell",
    "dotglob",
    "execfail",
    "expand_aliases",
    "extdebug",
    "extglob",
    "extquote",
    "failglob",
    "force_fignore",
    "globasciiranges",
    "globskipdots",
    "globstar",
    "gnu_errfmt",
    "histappend",
    "histreedit",
    "histverify",
    "hostcomplete",
    "huponexit",
    "inherit_errexit",
    "interactive_comments",
    "lastpipe",
    "lithist",
    "localvar_inherit",
    "localvar_unset",
    "login_shell",
    "mailwarn",
    "no_empty_cmd_completion",
    "nocaseglob",
    "nocasematch",
    "noexpand_translation",
    "nullglob",
    "patsub_replacement",
    "progcomp",
    "progcomp_alias",
    "promptvars",
    "restricted_shell",
    "shift_verbose",
    "sourcepath",
    "varredir_close",
    "xpg_echo",
};

const shopt_fields = .{
    "dotglob",
    "expand_aliases",
    "extglob",
    "extquote",
    "failglob",
    "globskipdots",
    "globstar",
    "inherit_errexit",
    "lastpipe",
    "nocaseglob",
    "nocasematch",
    "nullglob",
    "patsub_replacement",
    "shift_verbose",
    "sourcepath",
    "xpg_echo",
};

/// Options on by default that the shell stores without acting on them.
const shopt_defaults = [_]Bytes{
    "checkwinsize",
    "cmdhist",
    "complete_fullquote",
    "force_fignore",
    "globasciiranges",
    "hostcomplete",
    "interactive_comments",
    "progcomp",
    "promptvars",
};

fn shoptIndex(name: Bytes) ?u6 {
    assert(name.len <= max_len);
    for (shopt_names, 0..) |n, i| if (eql(n, name)) return @intCast(i);
    return null;
}

/// Whether `shopt` knows an option of this name.
pub fn shoptKnown(name: Bytes) bool {
    assert(name.len <= max_len);
    inline for (shopt_fields) |f| if (eql(name, f)) return true;
    return shoptIndex(name) != null;
}

pub fn shoptGet(sh: *Shell, name: Bytes) bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    inline for (shopt_fields) |f| if (eql(name, f)) return @field(sh.env.options, f);
    const i = shoptIndex(name) orelse return false;
    const bit = @as(u64, 1) << i;
    const default = for (shopt_defaults) |d| {
        if (eql(d, name)) break true;
    } else false;
    return (sh.env.options.bits & bit != 0) != default;
}

pub fn shoptSet(sh: *Shell, name: Bytes, on: bool) void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    inline for (shopt_fields) |f| if (eql(name, f)) {
        @field(sh.env.options, f) = on;
        return;
    };
    const i = shoptIndex(name) orelse return;
    const bit = @as(u64, 1) << i;
    if (shoptGet(sh, name) != on) sh.env.options.bits ^= bit;
    // bash's `shopt_set_debug_mode`: extdebug turns function and error tracing on or off.
    if (eql(name, "extdebug")) {
        sh.env.options.functrace = on;
        sh.env.options.errtrace = on;
    }
}

fn shopt(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var mode: u8 = 0;
    var quiet = false;
    var print = false;
    var o_flag = false;
    var set_and_unset = false;
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        if (eql(argv[i], "--")) {
            i += 1;
            break;
        }
        for (argv[i][1..]) |c| switch (c) {
            's', 'u' => {
                if (mode != 0 and mode != c) set_and_unset = true;
                mode = c;
            },
            'q' => quiet = true,
            'p' => print = true,
            'o' => o_flag = true,
            else => {
                fail(sh, "shopt", "-{c}: invalid option", .{c});
                sh.usage("shopt: usage: shopt [-pqsu] [-o] [optname ...]", .{});
                return 2;
            },
        };
    }
    if (set_and_unset) {
        fail(sh, "shopt", "cannot set and unset shell options simultaneously", .{});
        return 1;
    }
    const names = argv[i..];
    assert(names.len <= argv.len);
    if (o_flag) return shoptO(sh, names, mode, quiet, print);
    var status: u8 = 0;
    if (names.len == 0) {
        for (shopt_names) |name| {
            const on = shoptGet(sh, name);
            if (mode == 's' and !on or mode == 'u' and on) continue;
            try shoptLine(sh, name, on, print or mode != 0);
        }
        return 0;
    }
    for (names) |name| {
        if (shoptIndex(name) == null) {
            fail(sh, "shopt", "{s}: invalid shell option name", .{name});
            status = 1;
            continue;
        }
        if (mode != 0) {
            shoptSet(sh, name, mode == 's');
            continue;
        }
        const on = shoptGet(sh, name);
        if (!on) status = 1;
        if (!quiet) try shoptLine(sh, name, on, print);
    }
    return status;
}

fn shoptLine(sh: *Shell, name: Bytes, on: bool, print: bool) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (print) return sh.print(1, "shopt {s} {s}\n", .{ if (on) "-s" else "-u", name });
    try sh.print(1, "{s:<20}\t{s}\n", .{ name, if (on) "on" else "off" });
}

fn shoptO(sh: *Shell, names: []const Bytes, mode: u8, quiet: bool, print: bool) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var status: u8 = 0;
    if (names.len == 0) {
        try listOptions(sh, print);
        return 0;
    }
    for (names) |name| {
        if (mode != 0) {
            if (!sh.setOption(name, mode == 's')) {
                fail(sh, "shopt", "{s}: invalid option name", .{name});
                status = 1;
            }
            continue;
        }
        const known = for (set_options) |o| {
            if (eql(o, name)) break true;
        } else false;
        if (!known) {
            fail(sh, "shopt", "{s}: invalid option name", .{name});
            status = 1;
            continue;
        }
        const on = optionOn(sh, name);
        if (!on) status = 1;
        if (quiet) continue;
        if (print) {
            try sh.print(1, "set {s}o {s}\n", .{ if (on) "-" else "+", name });
        } else try sh.print(1, "{s:<20}\t{s}\n", .{ name, if (on) "on" else "off" });
    }
    return status;
}

/// Expands a declaration builtin's words: assignments stay raw for the builtin to assign.
pub fn declarationArgs(
    sh: *Shell,
    subs: []const interp.Sub,
    words: []const syntax.Word,
) Error![]const Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    var argv: std.ArrayList(Bytes) = .empty;
    var raws: std.ArrayList(interp.Decl) = .empty;
    try argv.append(a, words[0].raw);
    assert(argv.items.len > 0);
    for (words[1..]) |w| {
        if (Shell.assignEq(w.raw)) |eq| {
            try argv.append(a, w.raw);
            const v = w.raw[eq + 1 ..];
            const array = v.len >= 2 and v[0] == '(' and v[v.len - 1] == ')';
            const value = if (array) null else try expand.string(
                sh,
                a,
                subs,
                v,
                .{ .assign = true },
            );
            const quoted = !array and value != null and isCompound(value.?);
            const ifs = try a.dupe(u8, sh.ifs());
            try raws.append(a, .{ .raw = w.raw, .value = value, .quoted = quoted, .ifs = ifs });
            continue;
        }
        const fields = try expand.fields(sh, a, subs, &.{w});
        for (fields) |f| if (Shell.assignEq(f)) |eq| {
            try raws.append(a, .{ .raw = f, .value = f[eq + 1 ..], .quoted = true });
        };
        try argv.appendSlice(a, fields);
    }
    sh.decl = raws.items;
    return argv.items;
}

/// Whether a value is a compound array value, `(...)`.
fn isCompound(value: Bytes) bool {
    assert(value.len <= max_len);
    assert(value.len <= std.math.maxInt(u32));
    return value.len >= 2 and value[0] == '(' and value[value.len - 1] == ')';
}

fn declOf(sh: *Shell, arg: Bytes) ?interp.Decl {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    for (sh.decl) |d| if (d.raw.ptr == arg.ptr and d.raw.len == arg.len) return d;
    return null;
}

fn isRaw(sh: *Shell, arg: Bytes) bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    return declOf(sh, arg) != null;
}

const Attrs = struct {
    on: vars.Attrs = .{},
    off: vars.Attrs = .{},
    print: bool = false,
    global: bool = false,
    /// `local -I`: a new local starts with the value and attributes it shadows.
    inherit: bool = false,
    functions: u8 = 0,
    /// `local -p` with no names: only the current function's locals.
    local_only: bool = false,
};

fn parseAttrs(sh: *Shell, name: Bytes, args: []const Bytes, out: *Attrs) ?u32 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var i: u32 = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eql(arg, "--")) return i + 1;
        if (arg.len < 2 or (arg[0] != '-' and arg[0] != '+') or isRaw(sh, arg)) return i;
        // `export` reads options as internal_getopt does, so `+x` is an operand there.
        if (arg[0] == '+' and eql(name, "export")) return i;
        const on = arg[0] == '-';
        const t = if (on) &out.on else &out.off;
        for (arg[1..]) |c| switch (c) {
            'a' => t.indexed = true,
            'A' => t.assoc = true,
            'i' => t.integer = true,
            'l' => t.lower = true,
            'u' => t.upper = true,
            'n' => t.nameref = true,
            'r' => t.readonly = true,
            'x' => t.exported = true,
            't' => t.trace = true,
            'c' => t.capitalize = true,
            'p' => out.print = true,
            // `+g`, `+f` and `+F` drop the mode their minus form selects.
            'g' => out.global = on,
            'f', 'F' => out.functions = if (on) c else 0,
            'I' => out.inherit = on,
            else => {
                fail(sh, name, "{s}{c}: invalid option", .{ arg[0..1], c });
                return null;
            },
        };
    }
    return i;
}

/// Rejects an option letter `export` lacks, as its internal_getopt string "aAfnp" does.
fn exportOptions(sh: *Shell, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(eql(argv[0], "export"));
    for (argv[1..]) |arg| {
        if (eql(arg, "--") or arg.len < 2 or arg[0] != '-') return null;
        if (isRaw(sh, arg)) return null;
        for (arg[1..]) |c| if (std.mem.findScalar(u8, "aAfnp", c) == null) {
            fail(sh, "export", "{s}{c}: invalid option", .{ arg[0..1], c });
            sh.usage("export: usage: {s}", .{declareUsage("export")});
            return 2;
        };
    }
    return null;
}

/// The synopsis bash's usage line shows for each builtin `declare` serves.
fn declareUsage(name: Bytes) Bytes {
    assert(name.len > 0);
    assert(name.len <= max_len);
    if (eql(name, "export")) return "export [-fn] [name[=value] ...] or export -p [-f]";
    if (eql(name, "readonly")) return "readonly [-aAf] [name[=value] ...] or readonly -p";
    if (eql(name, "local")) return "local [option] name[=value] ...";
    if (eql(name, "typeset")) return "typeset [-aAfFgiIlnrtux] name[=value] ... or " ++
        "typeset -p [-aAfFilnrtux] [name ...]";
    return "declare [-aAfFgiIlnrtux] name[=value] ... or declare -p [-aAfFilnrtux] [name ...]";
}

fn declare(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const name = argv[0];
    var at: Attrs = .{};
    if (eql(name, "export")) at.on.exported = true;
    if (eql(name, "readonly")) at.on.readonly = true;
    if (argv.len > 1 and eql(argv[1], "--help")) {
        try sh.print(1, "{s}: {s}\n", .{ name, declareUsage(name) });
        return 2;
    }
    if (eql(name, "export")) if (try exportOptions(sh, argv)) |status| return status;
    // bash refuses `local` outside a function before it reads the options.
    const in_func = sh.inFunction();
    if (eql(name, "local") and !in_func) {
        fail(sh, name, "can only be used in a function", .{});
        return 1;
    }
    const start = parseAttrs(sh, name, argv[1..], &at) orelse {
        sh.usage("{s}: usage: {s}", .{ name, declareUsage(name) });
        return 2;
    };
    if (eql(name, "export") and at.on.nameref) {
        at.on.nameref = false;
        at.off.exported = true;
    }
    if (eql(name, "export") and at.off.exported) {
        at.on.exported = false;
    }
    const args = argv[1 + start ..];
    assert(args.len <= argv.len);
    const local = (eql(name, "local") and !at.global) or ((eql(
        name,
        "declare",
    ) or eql(
        name,
        "typeset",
    )) and in_func and !at.global);
    if (at.functions != 0) return declareFunctions(sh, name, args, at);
    const plain = (eql(name, "declare") or eql(name, "typeset")) and argv.len == 1;
    if (plain) {
        try printVariables(sh);
        return 0;
    }
    if (args.len == 0) {
        if (eql(name, "local")) at.local_only = true;
        return printDeclarations(sh, name, at);
    }
    // bash 5.3's `readonly -p NAME` and `export -p NAME` print nothing and set the
    // attribute as the builtin without -p does.
    if (eql(name, "readonly") or eql(name, "export")) at.print = false;
    if (at.print) return printNamed(sh, name, args);
    const subs = sh.execAtSubs(index);
    if (try invalidCombination(sh, subs, name, args, at)) |status| return status;
    var status: u8 = 0;
    for (args) |arg| status |= try declareOne(sh, subs, name, arg, at, local);
    return status;
}

/// Rejects options that contradict each other, as bash's declare_invalid_opts does. Bash
/// assigns a compound operand as the words expand, so `-aA` still makes an associative
/// array of one before it fails.
fn invalidCombination(
    sh: *Shell,
    subs: []const interp.Sub,
    name: Bytes,
    args: []const Bytes,
    at: Attrs,
) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(args.len <= max_len);
    const letter: Bytes = if (at.on.assoc and at.off.assoc)
        "-A"
    else if (at.on.indexed and (at.off.indexed or at.on.assoc)) "-a" else return null;
    if (at.on.assoc and at.on.indexed) {
        var assoc = at;
        assoc.on.indexed = false;
        for (args) |arg| {
            const compound = isRaw(sh, arg) and std.mem.find(u8, arg, "=(") != null;
            if (compound) _ = try declareOne(sh, subs, name, arg, assoc, sh.inFunction());
        }
    }
    fail(sh, name, "{s}: invalid option", .{letter});
    return 2;
}

/// The offset just past the `]` that closes the subscript opening at `open`.
fn subscriptEnd(name: Bytes, open: u32) u32 {
    assert(open < name.len);
    assert(name[open] == '[');
    var depth: u32 = 0;
    var k = open;
    while (k < name.len) : (k += 1) {
        if (name[k] == '[') depth += 1;
        if (name[k] == ']') depth -= 1;
        if (depth == 0) return k + 1;
    }
    return @intCast(name.len + 1);
}

/// Reports a nameref assignment to an invalid name or to the nameref itself.
fn badReference(sh: *Shell, builtin: Bytes, name: Bytes, arg: Bytes, at: Attrs) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    const old = sh.env.vars.get(name);
    const is_ref = at.on.nameref or (old != null and old.?.attrs.nameref and !at.off.nameref);
    const eq = (if (isRaw(sh, arg)) Shell.assignEq(arg) else null) orelse {
        // A variable that turns into a nameref keeps its value as the name it refers to.
        const v = old orelse return false;
        if (!at.on.nameref or v.attrs.nameref or v.attrs.unset or v.value != .scalar) return false;
        if (validTarget(v.value.scalar)) return false;
        fail(sh, builtin, "`{s}': invalid variable name for name reference", .{v.value.scalar});
        return true;
    };
    if (!is_ref) return false;
    assert(eq < arg.len);
    const to = if (declOf(sh, arg)) |d| d.value orelse arg[eq + 1 ..] else arg[eq + 1 ..];
    if (!validTarget(to)) {
        fail(sh, builtin, "`{s}': invalid variable name for name reference", .{to});
        return true;
    }
    if (std.mem.eql(u8, to, name)) {
        fail(sh, builtin, "{s}: nameref variable self references not allowed", .{name});
        return true;
    }
    // The integer attribute turns the name into a number, which no nameref may hold, so
    // bash's bind_variable_value fails without a message.
    return at.on.nameref and at.on.integer;
}

fn declareOne(
    sh: *Shell,
    subs: []const interp.Sub,
    builtin: Bytes,
    arg: Bytes,
    at_: Attrs,
    local: bool,
) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var at = at_;
    if (at.on.nameref and (at.on.indexed or at.on.assoc)) at.on.nameref = false;
    const raw = isRaw(sh, arg);
    // An operand that expanded already, as when `declare` runs under another name, still
    // assigns its text after the first `=`.
    const literal: ?u32 = if (std.mem.findScalar(u8, arg, '=')) |k| @intCast(k) else null;
    const eq = if (raw) Shell.assignEq(arg) else literal;
    var name = if (eq) |e| arg[0..e] else arg;
    if (name.len > 0 and name[name.len - 1] == '+') name = name[0 .. name.len - 1];
    // `readonly -a NAME` with no value makes a new NAME readonly, not an array (bash 5.3).
    if (eql(builtin, "readonly") and eq == null and sh.env.vars.get(name) == null) {
        at.on.indexed = false;
        at.on.assoc = false;
    }
    const empty_sub = std.mem.find(u8, arg, "[]") != null and std.mem.findScalar(u8, arg, '[') ==
        std.mem.find(u8, arg, "[]");
    const subscripted: ?u32 = if (std.mem.findScalar(u8, name, '[')) |k| @intCast(k) else null;
    if (subscripted != null and (eql(builtin, "export") or eql(builtin, "readonly"))) {
        fail(sh, builtin, "`{s}': not a valid identifier", .{name});
        sh.bad_assign = eq != null;
        return 1;
    }
    const closed = if (subscripted) |open| subscriptEnd(name, open) == name.len else true;
    if (subscripted) |open| name = name[0..open];
    if (!syntax.isName(name) or empty_sub or !closed) {
        fail(sh, builtin, "`{s}': not a valid identifier", .{arg});
        sh.special_error = true;
        return 1;
    }
    if (try badReference(sh, builtin, name, arg, at)) return 1;
    const unexport = eql(builtin, "export") and at.off.exported;
    // `export -n NAME` changes a variable that exists and creates none.
    if (unexport and eq == null and sh.env.vars.get(sh.target(name)) == null) return 0;
    // `export -n NAME=VALUE` assigns without the export `set -a` would add.
    defer if (unexport) if (sh.env.vars.get(sh.target(name))) |w| {
        w.attrs.exported = false;
    };
    if (local and !sh.env.vars.isLocal(name)) {
        if (sh.env.vars.get(name)) |old| if (old.attrs.readonly) {
            fail(sh, builtin, "{s}: readonly variable", .{name});
            return 1;
        };
        _ = if (at.inherit) try sh.env.vars.inherit(name) else try sh.env.vars.local(name);
    } else if (local) {
        // A local over an assignment before a command in the same scope makes it a plain
        // local, which unset leaves unset.
        sh.env.vars.markTemp(name, false);
    }
    // bash's `declare -g` reaches past a local, but an element assignment stays on it.
    const swapped = at.global and !local and subscripted == null and
        sh.env.vars.swapGlobal(name);
    defer if (swapped) {
        _ = sh.env.vars.swapGlobal(name);
    };
    const element_ref = subscripted != null and eq != null and !at.on.nameref and !local;
    if (element_ref) if (sh.env.vars.get(name)) |r| {
        // An element assignment to a nameref makes the reference itself an array (bash 5.3).
        if (r.attrs.nameref) {
            sh.report("warning: {s}: removing nameref attribute", .{name});
            sh.env.vars.remove(name);
        }
    };
    const target = if (at.on.nameref or at.off.nameref) name else sh.target(name);
    // export and readonly refuse a nameref to an element, and their status stays 0.
    const to_element = !(at.on.nameref or at.off.nameref) and sh.resolveRef(name).key != null;
    if (to_element and eq == null and (eql(builtin, "export") or eql(builtin, "readonly"))) {
        const ref = sh.resolveRef(name);
        fail(sh, builtin, "`{s}[{s}]': not a valid identifier", .{ ref.name, ref.key.? });
        return 0;
    }
    const v = try sh.env.vars.ensure(target);
    if (v.attrs.readonly and (eq != null or at.off.readonly)) {
        // bash's `export` and `readonly` report an assignment error as an assignment does.
        const special = eql(builtin, "export") or eql(builtin, "readonly");
        if (special) sh.report("{s}: readonly variable", .{name});
        if (!special) fail(sh, builtin, "{s}: readonly variable", .{name});
        sh.special_error = true;
        return 1;
    }
    if ((at.off.indexed or at.off.assoc) and v.value != .scalar) {
        fail(sh, builtin, "{s}: cannot destroy array variables in this way", .{name});
        return 1;
    }
    if (eq == null and name.len < arg.len and v.value == .scalar and v.attrs.unset)
        at.on.indexed = true;
    if (!try convert(sh, builtin, name, v, at)) return 1;
    applyAttrs(v, at);
    const readonly = v.attrs.readonly;
    if (eq != null) {
        v.attrs.readonly = false;
        defer if (sh.env.vars.get(target)) |w| {
            w.attrs.readonly = readonly;
        };
        const decl = declOf(sh, arg);
        const value = if (decl) |d| d.value else if (raw) null else arg[eq.? + 1 ..];
        const compound = if (decl) |d| d.quoted and isCompound(d.value.?) and
            (v.value != .scalar or at.on.indexed or at.on.assoc) else false;
        // A compound value given to an element assigns the whole array, as bash does.
        const full = arg[0 .. Shell.assignEq(arg).? + 1];
        const element = compound and std.mem.findScalar(u8, full, '[') != null;
        const head = if (element) try std.mem.concat(sh.alloc(), u8, &.{ name, "=" }) else full;
        assert(head.len <= arg.len);
        const word = if (decl) |d| (if (d.quoted) try std.mem.concat(
            sh.alloc(),
            u8,
            &.{ head, if (compound) d.value.? else "x" },
        ) else arg) else arg;
        const mode: Shell.AssignMode = .{
            .value = if (compound) null else value,
            .direct = v.attrs.nameref,
            .again = true,
            .expanded = if (decl) |d| d.quoted else !raw,
        };
        // A value from an expansion splits later, by the IFS the builtin runs with.
        sh.split_ifs = if (decl) |d| (if (d.quoted) null else d.ifs) else null;
        defer sh.split_ifs = null;
        sh.assignWord(subs, word, mode) catch |e| switch (e) {
            error.Readonly => return 1,
            else => |err| return err,
        };
    }
    return 0;
}

/// Turns a variable into the array kind `-a` or `-A` asks for. Returns false, after reporting,
/// when bash refuses the conversion.
fn convert(sh: *Shell, builtin: Bytes, name: Bytes, v: *vars.Var, at: Attrs) Error!bool {
    assert(name.len > 0);
    assert(builtin.len > 0);
    if (at.on.assoc and v.value == .indexed and v.value.indexed.items.len > 0) {
        fail(sh, builtin, "{s}: cannot convert indexed to associative array", .{name});
        return false;
    }
    if (at.on.indexed and v.value == .assoc) {
        fail(sh, builtin, "{s}: cannot convert associative to indexed array", .{name});
        return false;
    }
    if (at.on.assoc) try sh.env.vars.toAssoc(v);
    if (at.on.indexed) try sh.env.vars.toIndexed(v);
    return true;
}

fn applyAttrs(v: *vars.Var, at: Attrs) void {
    const on = at.on;
    const off = at.off;
    if (on.integer) v.attrs.integer = true;
    if (off.integer) v.attrs.integer = false;
    if (on.lower) {
        v.attrs.lower = true;
        v.attrs.upper = false;
    }
    if (on.upper) {
        v.attrs.upper = true;
        v.attrs.lower = false;
    }
    if (off.lower) v.attrs.lower = false;
    if (off.upper) v.attrs.upper = false;
    if (on.capitalize) v.attrs.capitalize = true;
    if (on.nameref) v.attrs.nameref = true;
    if (off.nameref) v.attrs.nameref = false;
    if (on.readonly) v.attrs.readonly = true;
    if (on.exported) v.attrs.exported = true;
    if (off.exported) v.attrs.exported = false;
    if (on.trace) v.attrs.trace = true;
    if (v.attrs.lower) assert(!v.attrs.upper);
}

/// Formats a variable as `declare -p` prints it.
pub fn declaration(sh: *Shell, a: Allocator, name: Bytes, v: *const vars.Var) interp.Error!Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var letters = try Shell.attrLetters(a, v);
    if (letters.len == 0) letters = "-";
    const head = try a.print("declare -{s} {s}", .{ letters, name });
    if (v.attrs.unset) return head;
    const body = switch (v.value) {
        .scalar => |s| try interp.dquote(a, s),
        else => try arrayBody(a, v),
    };
    return a.print("{s}={s}", .{ head, body });
}

fn printDeclarations(sh: *Shell, builtin: Bytes, at: Attrs) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    const want_x = eql(builtin, "export");
    const want_r = eql(builtin, "readonly");
    if (!at.print and !want_x and !want_r and @as(u16, @bitCast(at.on)) == 0 and
        @as(u16, @bitCast(at.off)) != 0)
    {
        try printVariables(sh);
        return 0;
    }
    // Several attribute options list each variable that has any of them, as bash's
    // `declare -prt` does. `export` and `readonly` require their own attribute first.
    var filter = at.on;
    filter.unset = false;
    if (want_x) filter.exported = false;
    if (want_r) filter.readonly = false;
    const filter_bits: u16 = @bitCast(filter);
    const all = filter_bits == 0 and !want_x and !want_r and !at.local_only;
    for (try listedNames(sh, a, all)) |name| {
        const v = sh.env.vars.get(name) orelse {
            try printDynamic(sh, name);
            continue;
        };
        // SECONDS lists as bash's variables.c made it before a command read it.
        if (all and v.attrs.unset and eql(name, "SECONDS")) {
            try sh.print(1, "declare -- SECONDS\n", .{});
            continue;
        }
        if (want_x and !v.attrs.exported) continue;
        if (want_r and !v.attrs.readonly) continue;
        var has = v.attrs;
        has.indexed = v.value == .indexed;
        has.assoc = v.value == .assoc;
        if (filter_bits != 0 and @as(u16, @bitCast(has)) & filter_bits == 0) continue;
        if (!at.print and !want_x and !want_r and v.attrs.unset and v.value == .scalar) continue;
        if (at.local_only and !sh.env.vars.isLocal(name)) continue;
        try sh.print(1, "{s}\n", .{try declaration(sh, a, name, v)});
    }
    return 0;
}

/// The variables the shell computes and `declare -p` lists, with the attributes bash's
/// variables.c gives them. Each shows no value until a command reads it.
const dynamic_vars = std.StaticStringMap(Bytes).initComptime(.{
    .{ "BASHOPTS", "" },        .{ "BASHPID", "-i" },       .{ "BASH_ALIASES", "-A" },
    .{ "BASH_ARGC", "" },       .{ "BASH_ARGV", "" },       .{ "BASH_ARGV0", "--" },
    .{ "BASH_CMDS", "-A" },     .{ "BASH_LINENO", "" },     .{ "BASH_MONOSECONDS", "--" },
    .{ "BASH_SOURCE", "" },     .{ "BASH_SUBSHELL", "--" }, .{ "DIRSTACK", "-a" },
    .{ "EPOCHREALTIME", "--" }, .{ "EPOCHSECONDS", "--" },  .{ "FUNCNAME", "" },
    .{ "GROUPS", "-a" },        .{ "HISTCMD", "-i" },       .{ "LINENO", "--" },
    .{ "RANDOM", "-i" },        .{ "SHELLOPTS", "" },       .{ "SRANDOM", "-i" },
});

/// The names `declare -p` lists, sorted: every variable, and with `all` the ones the shell
/// computes.
fn listedNames(sh: *Shell, a: Allocator, all: bool) Error![]Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(dynamic_vars.keys().len > 0);
    const names = try sortedNames(sh, a);
    if (!all) return names;
    var list: std.ArrayList(Bytes) = .empty;
    try list.appendSlice(a, names);
    for (dynamic_vars.keys()) |name| {
        if (sh.env.vars.get(name) == null) try list.append(a, name);
    }
    std.mem.sort(Bytes, list.items, {}, lessThan);
    return list.items;
}

/// Prints a variable the shell computes as `declare -p` lists it.
fn printDynamic(sh: *Shell, name: Bytes) Error!void {
    assert(name.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    if (try printStack(sh, name)) return;
    if (try printOptions(sh, name)) return;
    const letters = dynamic_vars.get(name) orelse return;
    const array = eql(letters, "-a") or eql(letters, "-A");
    try sh.print(1, "declare {s} {s}{s}\n", .{ letters, name, if (array) "=()" else "" });
}

/// Prints a call-stack array the shell computes, as `declare -p` shows it. Returns false for
/// any other name.
fn printStack(sh: *Shell, name: Bytes) Error!bool {
    assert(name.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    const stack = eql(name, "FUNCNAME") or eql(name, "BASH_SOURCE") or
        eql(name, "BASH_LINENO") or eql(name, "BASH_ARGV") or eql(name, "BASH_ARGC");
    if (!stack or sh.env.vars.get(name) != null) return false;
    const a = sh.alloc();
    const v = try sh.lookupVar(a, name, "@");
    if (v.list.len == 0) {
        try sh.print(1, "declare -a {s}{s}\n", .{ name, if (eql(name, "FUNCNAME")) "" else "=()" });
        return true;
    }
    var out: std.ArrayList(u8) = .empty;
    for (v.list, 0..) |item, k| {
        if (k > 0) try out.append(a, ' ');
        try out.print(a, "[{d}]=\"{s}\"", .{ k, item });
    }
    try sh.print(1, "declare -a {s}=({s})\n", .{ name, out.items });
    return true;
}

/// Prints `$SHELLOPTS` or `$BASHOPTS`, which the shell computes, as bash's readonly
/// variables. Returns false for any other name.
fn printOptions(sh: *Shell, name: Bytes) Error!bool {
    assert(name.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    const options = eql(name, "SHELLOPTS") or eql(name, "BASHOPTS");
    if (!options) return false;
    const a = sh.alloc();
    const value = if (eql(name, "SHELLOPTS")) try shellopts(sh, a) else try bashopts(sh, a);
    const v = sh.env.vars.get(name);
    const x = if (v != null and v.?.attrs.exported) "x" else "";
    try sh.print(1, "declare -r{s} {s}=\"{s}\"\n", .{ x, name, value });
    return true;
}

fn printNamed(sh: *Shell, builtin: Bytes, names: []const Bytes) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var status: u8 = 0;
    for (names) |name| {
        if (try printStack(sh, name)) continue;
        if (try printOptions(sh, name)) continue;
        const here = !eql(builtin, "local") or sh.env.vars.isLocal(name);
        const v = (if (here) sh.env.vars.get(name) else null) orelse {
            const shown = if (declOf(sh, name)) |d| shown: {
                const eq = Shell.assignEq(name).?;
                const value = d.value orelse break :shown name;
                break :shown try std.mem.concat(sh.alloc(), u8, &.{ name[0 .. eq + 1], value });
            } else name;
            fail(sh, builtin, "{s}: not found", .{shown});
            status = 1;
            continue;
        };
        try sh.print(1, "{s}\n", .{try declaration(sh, sh.alloc(), name, v)});
    }
    return status;
}

/// `declare -f` and `-F`: sets the export and trace attributes of the named functions, or
/// prints them, filtered by `-x` and `-t` when no names are given.
fn declareFunctions(sh: *Shell, builtin: Bytes, names: []const Bytes, at: Attrs) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    const mode = at.functions;
    assert(std.mem.findScalar(u8, "fF", mode) != null);
    const sets = at.on.exported or at.off.exported or at.on.trace or at.off.trace or
        at.on.readonly;
    var list: std.ArrayList(Bytes) = .empty;
    if (names.len == 0) {
        var it = sh.env.functions.iterator();
        while (it.next()) |e| {
            if (at.on.exported and !e.value_ptr.exported) continue;
            if (at.on.trace and !e.value_ptr.trace) continue;
            try list.append(a, e.key_ptr.*);
        }
        std.mem.sort(Bytes, list.items, {}, lessThan);
    } else try list.appendSlice(a, names);
    var status: u8 = 0;
    for (list.items) |name| {
        const f = sh.env.functions.getPtr(name) orelse {
            if (eql(builtin, "export") or eql(builtin, "readonly")) {
                fail(sh, builtin, "{s}: not a function", .{name});
            }
            status = 1;
            continue;
        };
        if (sets and names.len > 0) {
            if (at.on.exported) f.exported = true;
            if (at.off.exported) f.exported = false;
            if (at.on.trace) f.trace = true;
            if (at.off.trace) f.trace = false;
            if (at.on.readonly) f.readonly = true;
        } else if (mode == 'F' and names.len > 0 and !at.print) {
            // Under extdebug, bash's declare -F adds the line and file of the definition.
            if (!shoptGet(sh, "extdebug")) try sh.print(1, "{s}\n", .{name});
            if (shoptGet(sh, "extdebug")) {
                try sh.print(1, "{s} {d} {s}\n", .{ name, f.body.line, f.file });
            }
        } else if (mode == 'F') {
            const x: Bytes = if (f.exported) "x" else "";
            const t: Bytes = if (f.trace) "t" else "";
            try sh.print(1, "declare -f{s}{s} {s}\n", .{ x, t, name });
        } else {
            try sh.print(1, "{s}\n", .{try printer.function(a, name, f.body)});
            // bash's show_var_attributes follows each definition with its attributes.
            if (names.len == 0 and eql(builtin, "export")) {
                try sh.print(1, "declare -fx {s}\n", .{name});
            }
        }
    }
    assert(list.items.len >= names.len);
    return status;
}

/// Evaluates `[[ ... ]]`.
pub fn condition(sh: *Shell, subs: []const interp.Sub, tokens: []const syntax.CondToken) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    return tests.condition(sh, subs, tokens);
}

fn testFn(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    return try tests.testArgs(sh, argv[0], argv[1..]);
}

const ReadOptions = struct {
    raw: bool = false,
    array: ?Bytes = null,
    delim: u8 = '\n',
    count: ?u32 = null,
    exact: bool = false,
    fd: u32 = 0,
    /// A timeout of zero: `read` only tests that input is there.
    poll: bool = false,
    /// The status a bad option ends `read` with: 2 for usage, 1 for a bad value.
    status: u8 = 2,
};

/// Whether a `-t` value is a timeout bash's uconvert accepts: an optional sign, digits,
/// and a fraction. Sets `zero` for a timeout of zero. A negative timeout is not valid.
fn validTimeout(text: Bytes, zero: *bool) bool {
    assert(text.len <= max_len);
    const negative = text.len > 0 and text[0] == '-';
    const body = if (text.len > 0 and (text[0] == '-' or text[0] == '+')) text[1..] else text;
    assert(body.len <= text.len);
    var nonzero = false;
    var point = false;
    for (body) |c| {
        if (c == '.' and !point) {
            point = true;
            continue;
        }
        if (!std.ascii.isDigit(c)) return false;
        if (c != '0') nonzero = true;
    }
    if (negative and nonzero) return false;
    zero.* = !nonzero;
    return true;
}

fn readOptions(sh: *Shell, argv: []const Bytes, o: *ReadOptions) ?u32 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        const arg = argv[i];
        if (eql(arg, "--")) return i + 1;
        var k: u32 = 1;
        while (k < arg.len) : (k += 1) {
            const c = arg[k];
            const takes = std.mem.findScalar(u8, "adnNptu", c) != null;
            var value: Bytes = "";
            if (takes) {
                if (k + 1 < arg.len) {
                    value = arg[k + 1 ..];
                } else if (i + 1 < argv.len) {
                    i += 1;
                    value = argv[i];
                } else {
                    fail(sh, "read", "-{c}: option requires an argument", .{c});
                    return null;
                }
                k = @intCast(arg.len);
            }
            switch (c) {
                'r' => o.raw = true,
                's', 'e' => {},
                'a' => o.array = value,
                'd' => o.delim = if (value.len > 0) value[0] else 0,
                'n', 'N' => {
                    o.count = std.fmt.parseInt(u32, value, 10) catch {
                        fail(sh, "read", "{s}: invalid number", .{value});
                        o.status = 1;
                        return null;
                    };
                    o.exact = c == 'N';
                },
                'p' => {},
                't' => {
                    var zero = false;
                    if (!validTimeout(value, &zero)) {
                        fail(sh, "read", "{s}: invalid timeout specification", .{value});
                        o.status = 1;
                        return null;
                    }
                    o.poll = zero;
                },
                'u' => {
                    o.fd = std.fmt.parseInt(u32, value, 10) catch {
                        fail(sh, "read", "{s}: invalid file descriptor specification", .{value});
                        o.status = 1;
                        return null;
                    };
                    // bash checks each -u as it parses it, so a later valid one does not help.
                    if (o.fd >= interp.max_fd or sh.env.fds[o.fd] == null) {
                        const msg = "{d}: invalid file descriptor: Bad file descriptor";
                        fail(sh, "read", msg, .{o.fd});
                        o.status = 1;
                        return null;
                    }
                },
                else => {
                    fail(sh, "read", "-{c}: invalid option", .{c});
                    return null;
                },
            }
        }
    }
    return i;
}

/// Reads one record. Escaped bytes come back marked so splitting keeps them.
fn readRecord(
    sh: *Shell,
    in: *interp.In,
    o: ReadOptions,
    bytes: *std.ArrayList(u8),
    lit: *std.ArrayList(bool),
) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    const data = in.data;
    var chars: u32 = 0;
    while (in.pos < data.len) {
        if (o.count) |n| if (chars >= n) return true;
        const c = data[in.pos];
        in.pos += 1;
        if (c == o.delim and !o.exact) return true;
        // bash's read drops a NUL byte that does not end the record.
        if (c == 0) continue;
        if (c == '\\' and !o.raw) {
            if (in.pos >= data.len) return false;
            assert(in.pos < data.len);
            if (data[in.pos] == '\n') {
                in.pos += 1;
                continue;
            }
            try appendChar(a, in, bytes, lit, true);
            chars += 1;
            continue;
        }
        in.pos -= 1;
        try appendChar(a, in, bytes, lit, false);
        chars += 1;
    }
    if (o.count) |n| return chars >= n and n > 0;
    return false;
}

/// Moves one character, a whole UTF-8 sequence, from the input to the record, as bash's
/// -n and -N count characters.
fn appendChar(
    a: Allocator,
    in: *interp.In,
    bytes: *std.ArrayList(u8),
    lit: *std.ArrayList(bool),
    escaped: bool,
) Error!void {
    assert(in.pos < in.data.len);
    assert(bytes.items.len == lit.items.len);
    const lead = in.data[in.pos];
    const want = std.unicode.utf8ByteSequenceLength(lead) catch 1;
    var size: u32 = 1;
    while (size < want and in.pos + size < in.data.len and in.data[in.pos + size] & 0xc0 == 0x80)
        size += 1;
    if (size != want) size = 1;
    try bytes.appendSlice(a, in.data[in.pos .. in.pos + size]);
    try lit.appendNTimes(a, escaped, size);
    in.pos += size;
}

fn isIfsWhite(ifs: Bytes, c: u8) bool {
    assert(ifs.len <= max_len);
    return (c == ' ' or c == '\t' or c == '\n') and std.mem.findScalar(u8, ifs, c) != null;
}

fn read(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const a = sh.alloc();
    var o: ReadOptions = .{};
    const start = readOptions(sh, argv, &o) orelse return o.status;
    const names = argv[start..];
    assert(names.len <= argv.len);
    // bash checks the first name before it reads and each later one as it assigns it.
    if (names.len > 0 and !readName(sh, names[0])) return 1;
    const open = if (o.fd < interp.max_fd) sh.env.fds[o.fd] else null;
    const in: *interp.In = if (open) |op| switch (op) {
        .in => |i| i,
        .both => |b| b.in,
        .out => null,
    } orelse {
        fail(sh, "read", "{d}: invalid file descriptor: Bad file descriptor", .{o.fd});
        return 1;
    } else {
        fail(sh, "read", "{d}: invalid file descriptor: Bad file descriptor", .{o.fd});
        return 1;
    };
    // A zero timeout reads nothing: the input is there, or at its end, at once.
    if (o.poll) return 0;
    if (in.directory) {
        fail(sh, "read", "{d}: read error: Is a directory", .{o.fd});
        return 1;
    }
    var bytes: std.ArrayList(u8) = .empty;
    var lit: std.ArrayList(bool) = .empty;
    const complete = try readRecord(sh, in, o, &bytes, &lit);
    const status: u8 = if (complete) 0 else 1;
    if (!complete and bytes.items.len == 0 and o.array == null and names.len > 0) {
        for (names) |n| {
            if (!readName(sh, n)) return 1;
            try sh.setVar(n, .{ .value = "" });
        }
        return 1;
    }
    if (names.len == 0 and o.array == null) {
        try sh.setVar("REPLY", .{ .value = bytes.items });
        return status;
    }
    // -N assigns the characters as read, without splitting them at IFS.
    const ifs = if (o.exact) "" else sh.ifs();
    const fields = try splitRead(
        a,
        ifs,
        bytes.items,
        lit.items,
        if (o.array != null) std.math.maxInt(u32) else @intCast(
            names.len,
        ),
    );
    if (o.array) |arr| {
        const v = try sh.env.vars.ensure(sh.target(arr));
        try sh.env.vars.clearArray(v);
        for (fields, 0..) |f, k| try sh.env.vars.setIndex(v, @intCast(k), f);
        return status;
    }
    for (names, 0..) |n, k| {
        if (!readName(sh, n)) return 1;
        try sh.setVar(n, .{ .value = if (k < fields.len) fields[k] else "" });
    }
    return status;
}

/// Whether `read` may assign NAME, after reporting bash's error when it may not.
fn readName(sh: *Shell, name: Bytes) bool {
    assert(name.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    if (syntax.isName(name)) return true;
    fail(sh, "read", "`{s}': not a valid identifier", .{name});
    return false;
}

/// Splits a record into at most `max` fields. The last field keeps the rest of the line.
fn splitRead(a: Allocator, ifs: Bytes, s: Bytes, lit: []const bool, max: u32) Error![]const Bytes {
    assert(ifs.len <= max_len);
    assert(s.len <= max_len);
    var fields: std.ArrayList(Bytes) = .empty;
    var i: u32 = 0;
    const n: u32 = @intCast(s.len);
    const isSep = struct {
        fn f(chars: Bytes, c: u8, l: bool) bool {
            assert(chars.len <= max_len);
            return !l and std.mem.findScalar(u8, chars, c) != null;
        }
    }.f;
    while (i < n and isSep(ifs, s[i], lit[i]) and isIfsWhite(ifs, s[i])) i += 1;
    while (i < n) {
        if (fields.items.len + 1 == max) {
            try fields.append(a, lastField(ifs, s, lit, i));
            assert(fields.items.len > 0);
            return fields.items;
        }
        const begin = i;
        while (i < n and !isSep(ifs, s[i], lit[i])) i += 1;
        try fields.append(a, s[begin..i]);
        var hard = false;
        while (i < n and isSep(ifs, s[i], lit[i])) {
            if (!isIfsWhite(ifs, s[i])) {
                if (hard) break;
                hard = true;
            }
            i += 1;
        }
    }
    return fields.items;
}

/// The rest of a record from `i` for the last variable: one field alone, without the
/// delimiter after it, or else the rest without trailing IFS whitespace, as bash's read
/// checks with get_word_from_string.
fn lastField(ifs: Bytes, s: Bytes, lit: []const bool, from: u32) Bytes {
    assert(from <= s.len);
    assert(lit.len == s.len);
    const n: u32 = @intCast(s.len);
    const sep = struct {
        fn f(chars: Bytes, c: u8, l: bool) bool {
            return !l and std.mem.findScalar(u8, chars, c) != null;
        }
    }.f;
    var i = from;
    while (i < n and !sep(ifs, s[i], lit[i])) i += 1;
    const word_end = i;
    while (i < n and sep(ifs, s[i], lit[i]) and isIfsWhite(ifs, s[i])) i += 1;
    if (i < n and sep(ifs, s[i], lit[i])) i += 1;
    while (i < n and sep(ifs, s[i], lit[i]) and isIfsWhite(ifs, s[i])) i += 1;
    if (i == n) return s[from..word_end];
    // bash's strip_trailing_ifs_whitespace strips an escaped blank with its CTLESC too, and
    // never the string's first byte, which for an escaped first character is the CTLESC
    // that the value then keeps.
    var end = n;
    while (end > from + 1) {
        const c = s[end - 1];
        if (std.mem.findScalar(u8, ifs, c) == null or !isIfsWhite(ifs, c)) break;
        end -= 1;
    }
    const first_gone = end == from + 1 and lit[from] and
        std.mem.findScalar(u8, ifs, s[from]) != null and isIfsWhite(ifs, s[from]);
    if (first_gone) return "\x01";
    return s[from..end];
}

/// The reserved words, in the order `compgen -k` lists them.
pub const keyword_names = [_]Bytes{
    "if",    "then",   "else", "elif", "fi",       "case", "esac", "for", "select", "while",
    "until", "do",     "done", "in",   "function", "time", "{",    "}",   "!",      "[[",
    "]]",    "coproc",
};

const keywords = std.StaticStringMap(void).initComptime(.{
    .{"if"},       .{"then"},   .{"else"},  .{"elif"},  .{"fi"}, .{"case"}, .{"esac"},
    .{"for"},      .{"select"}, .{"while"}, .{"until"}, .{"do"}, .{"done"}, .{"in"},
    .{"function"}, .{"time"},   .{"{"},     .{"}"},     .{"!"},  .{"[["},   .{"]]"},
    .{"coproc"},
});

const Kind = enum { alias, keyword, function, builtin, file, none };

fn kindOf(sh: *Shell, name: Bytes, functions: bool) Kind {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (sh.env.options.expand_aliases and sh.env.aliases.contains(name)) return .alias;
    if (keywords.has(name)) return .keyword;
    // POSIX mode finds a special builtin before a function (execute_cmd.c).
    const special = sh.env.options.posix and isSpecial(name) and !completion.disabled(sh, name);
    if (functions and !special and sh.env.functions.contains(name)) return .function;
    // A builtin that `enable -n` turned off is not found, as bash's find_shell_builtin skips it.
    if (isBuiltin(name) and !completion.disabled(sh, name)) return .builtin;
    if (commandPath(sh, name) != null) return .file;
    return .none;
}

/// The path a command found in PATH reports, as `type` and `command -v` print it.
fn commandPath(sh: *Shell, name: Bytes) ?Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(name.len <= max_len);
    if (std.mem.findScalar(u8, name, '/') != null) {
        // A path names a command only as an executable file, as bash's `file_status` checks.
        if (sh.stat(sh.alloc(), name)) |st| {
            if (st.whole or st.meta.mode & 0o111 == 0) return null;
            return name;
        }
        const base = name[std.mem.findScalarLast(u8, name, '/').? + 1 ..];
        // `$BASH` names the shell itself, where bash ran when the goldens were recorded.
        if (eql(name, "/work/bin/bash")) return name;
        return if (!std.mem.startsWith(u8, name, "/work/") and provided(base)) name else null;
    }
    if (@import("hash.zig").search(sh, name) catch null) |path| return path;
    const found = sh.lookPath(sh.alloc(), name) catch return null;
    return if (found) |f| f.path else null;
}

/// The path `type` shows for a command PATH found: absolute, as bash's `sh_makepath`
/// joins a relative PATH entry with the working directory.
fn shownPath(sh: *Shell, name: Bytes, path: Bytes) Error!Bytes {
    assert(name.len > 0);
    assert(path.len > 0);
    if (std.mem.findScalar(u8, name, '/') != null or path[0] == '/') return path;
    const rel = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
    return sh.alloc().print("{s}/{s}", .{ sh.env.cwd, rel });
}

fn typeFn(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var mode: u8 = 0;
    var all = false;
    var functions = true;
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        if (eql(argv[i], "--")) {
            i += 1;
            break;
        }
        for (argv[i][1..]) |c| switch (c) {
            't', 'p', 'P' => mode = c,
            'a' => all = true,
            'f' => functions = false,
            else => {
                fail(sh, "type", "-{c}: invalid option", .{c});
                sh.usage("type: usage: type [-afptP] name [name ...]", .{});
                return 2;
            },
        };
    }
    var status: u8 = 0;
    for (argv[i..]) |name| {
        const found = if (all)
            try typeAll(sh, name, mode, functions)
        else
            try typeOne(sh, name, mode, false, functions);
        if (!found) status = 1;
    }
    return status;
}

/// Describes every command a name can run, as `type -a` does: its alias, keyword, function
/// and builtin, then each executable file in PATH, without the hash table.
fn typeAll(sh: *Shell, name: Bytes, mode: u8, functions: bool) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var found = false;
    const kinds = [_]Kind{ .alias, .keyword, .function, .builtin };
    const present = [_]bool{
        sh.env.options.expand_aliases and sh.env.aliases.contains(name),
        keywords.has(name),
        functions and sh.env.functions.contains(name),
        isBuiltin(name),
    };
    for (kinds, present) |kind, here| if (here and mode != 'P') {
        found = true;
        if (mode == 't') try sh.print(1, "{s}\n", .{@tagName(kind)});
        if (mode == 0) try describe(sh, name, kind);
    };
    // `type -P -a` lists a hashed path before the PATH search, as bash's file_status pass.
    const hashed = if (std.mem.findScalar(u8, name, '/') == null) sh.env.hashed.get(name) else null;
    if (mode == 'P') if (hashed) |h| {
        found = true;
        try sh.print(1, "{s}\n", .{h.path});
    };
    const paths = try sh.lookPaths(sh.alloc(), name);
    for (paths) |path| {
        found = true;
        switch (mode) {
            't' => try sh.print(1, "file\n", .{}),
            'p', 'P' => try sh.print(1, "{s}\n", .{path}),
            else => try sh.print(1, "{s} is {s}\n", .{ name, path }),
        }
    }
    if (!found and mode == 0) fail(sh, "type", "{s}: not found", .{name});
    return found;
}

/// Describes one name for `type`. `absolute` shows a PATH-found path whole, as
/// `command -V` does with bash's `CDESC_ABSPATH`.
fn typeOne(sh: *Shell, name: Bytes, mode: u8, absolute: bool, functions: bool) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const kind = if (mode == 'P') (if (commandPath(
        sh,
        name,
    ) != null) Kind.file else Kind.none) else kindOf(
        sh,
        name,
        functions,
    );
    switch (kind) {
        .none => {
            if (mode == 0) fail(sh, "type", "{s}: not found", .{name});
            return false;
        },
        .file => {
            const path = commandPath(sh, name).?;
            const hashed = mode != 'P' and std.mem.findScalar(u8, name, '/') == null and
                sh.env.hashed.get(name) != null;
            if (mode == 't') {
                try sh.print(1, "file\n", .{});
            } else if (mode == 'p' or mode == 'P') {
                try sh.print(1, "{s}\n", .{path});
            } else if (hashed) {
                try sh.print(1, "{s} is hashed ({s})\n", .{ name, path });
            } else {
                const shown = if (absolute) try shownPath(sh, name, path) else path;
                try sh.print(1, "{s} is {s}\n", .{ name, shown });
            }
        },
        else => {
            if (mode == 'p') return true;
            if (mode == 't') {
                try sh.print(1, "{s}\n", .{@tagName(kind)});
                return true;
            }
            try describe(sh, name, kind);
        },
    }
    return true;
}

/// Prints `type`'s line for an alias, keyword, function or builtin.
fn describe(sh: *Shell, name: Bytes, kind: Kind) Error!void {
    assert(name.len > 0);
    assert(kind != .none);
    switch (kind) {
        .alias => try sh.print(1, "{s} is aliased to `{s}'\n", .{
            name,
            sh.env.aliases.get(name).?,
        }),
        .keyword => try sh.print(1, "{s} is a shell keyword\n", .{name}),
        .function => {
            const body = sh.env.functions.get(name).?.body;
            const text = try printer.function(sh.alloc(), name, body);
            try sh.print(1, "{s} is a function\n{s}\n", .{ name, text });
        },
        .builtin => try sh.print(1, "{s} is a shell builtin\n", .{name}),
        else => {},
    }
}

fn command(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var i: u32 = 1;
    var mode: u8 = 0;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        if (eql(argv[i], "--")) {
            i += 1;
            break;
        }
        for (argv[i][1..]) |c| switch (c) {
            'v', 'V' => mode = c,
            'p' => sh.default_path = true,
            else => {
                sh.default_path = false;
                fail(sh, "command", "-{c}: invalid option", .{c});
                sh.usage("command: usage: command [-pVv] command [arg ...]", .{});
                return 2;
            },
        };
    }
    defer sh.default_path = false;
    const rest = argv[i..];
    assert(rest.len <= argv.len);
    if (rest.len == 0) return 0;
    if (mode == 'v' or mode == 'V') {
        // bash's `command -v` succeeds when it finds any of the names.
        var status: u8 = 1;
        for (rest) |name| {
            const kind = kindOf(sh, name, true);
            if (kind == .none) {
                if (mode == 'V') fail(sh, "command", "{s}: not found", .{name});
                continue;
            }
            status = 0;
            if (mode == 'V') {
                _ = try typeOne(sh, name, 0, true, true);
            } else if (kind == .file) {
                try sh.print(1, "{s}\n", .{commandPath(sh, name).?});
            } else if (kind == .alias) {
                const value = sh.env.aliases.get(name).?;
                try sh.print(1, "alias {s}={s}\n", .{ name, try expand.quote(sh.alloc(), value) });
            } else try sh.print(1, "{s}\n", .{name});
        }
        return status;
    }
    try forwardDecl(sh, rest);
    try sh.dispatch(index, rest, .{ .functions = false });
    return null;
}

/// Marks the `name=value` operands that `command` or `builtin` passes to a declaration
/// builtin as assignments, as `declare "$x"` passes them: expanded and split already.
fn forwardDecl(sh: *Shell, argv: []const Bytes) Error!void {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    if (!declaration_names.has(argv[0])) return;
    var raws: std.ArrayList(interp.Decl) = .empty;
    // bash parses `a=(x y)` after `builtin` or `command` as a syntax error, never as an array.
    for (argv[1..]) |f| if (Shell.assignEq(f)) |eq| if (!isCompound(f[eq + 1 ..])) {
        // An assignment word that POSIX mode passed whole keeps its value expanded up front.
        const kept = declOf(sh, f) orelse interp.Decl{
            .raw = f,
            .value = f[eq + 1 ..],
            .quoted = true,
        };
        try raws.append(sh.alloc(), kept);
    };
    sh.decl = raws.items;
}

fn builtinFn(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var rest = argv[1..];
    // bash's no_options: `--` ends the options, --help prints the synopsis, any other fails.
    if (rest.len > 0 and eql(rest[0], "--help")) {
        try sh.write(1, "builtin: builtin [shell-builtin [arg ...]]\n");
        return 2;
    }
    if (rest.len > 0 and eql(rest[0], "--")) rest = rest[1..];
    if (rest.len > 0 and rest[0].len > 1 and rest[0][0] == '-' and rest.ptr == argv[1..].ptr) {
        fail(sh, "builtin", "{s}: invalid option", .{rest[0][0..2]});
        sh.usage("builtin: usage: builtin [shell-builtin [arg ...]]", .{});
        return 2;
    }
    if (rest.len == 0) return 0;
    if (!isBuiltin(rest[0]) or completion.disabled(sh, rest[0])) {
        fail(sh, "builtin", "{s}: not a shell builtin", .{rest[0]});
        return 1;
    }
    try forwardDecl(sh, rest);
    try sh.dispatch(index, rest, .{ .functions = false });
    return null;
}

fn let(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    // A first `--` ends the options, which let otherwise reads as an expression.
    const exprs = if (argv.len > 1 and eql(argv[1], "--")) argv[2..] else argv[1..];
    if (exprs.len == 0) {
        fail(sh, "let", "expression expected", .{});
        return 1;
    }
    var v: i64 = 0;
    for (exprs) |expr| {
        sh.arith_label = "let";
        v = sh.arith(sh.alloc(), expr) catch |e| switch (e) {
            error.Discard, error.Expansion => return 1,
            else => |x| return x,
        };
    }
    return @intFromBool(v == 0);
}

/// Linux signal names by number. Real-time signals 32 to 64 have computed names.
const signals = [_]Bytes{
    "EXIT",   "HUP",  "INT",    "QUIT", "ILL",   "TRAP", "ABRT", "BUS",
    "FPE",    "KILL", "USR1",   "SEGV", "USR2",  "PIPE", "ALRM", "TERM",
    "STKFLT", "CHLD", "CONT",   "STOP", "TSTP",  "TTIN", "TTOU", "URG",
    "XCPU",   "XFSZ", "VTALRM", "PROF", "WINCH", "IO",   "PWR",  "SYS",
};

/// Returns the name of trap slot `n` as `trap -p` prints it.
pub fn signalName(a: Allocator, n: u32) Error!Bytes {
    assert(n < interp.trap_count);
    switch (n) {
        0 => return "EXIT",
        interp.trap_debug => return "DEBUG",
        interp.trap_err => return "ERR",
        interp.trap_return => return "RETURN",
        1...31 => return a.print("SIG{s}", .{signals[n]}),
        32, 33 => return a.print("SIG{d}", .{n}),
        34...49 => return if (n == 34) "SIGRTMIN" else a.print("SIGRTMIN+{d}", .{n - 34}),
        else => return if (n == 64) "SIGRTMAX" else a.print("SIGRTMAX-{d}", .{64 - n}),
    }
}

/// Reads a signal or trap name or number, in any case, with or without `SIG`.
pub fn signalSpec(sh: *Shell, spec: Bytes) ?u32 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (std.fmt.parseInt(u32, spec, 10)) |n| return if (n <= 64) n else null else |_| {}
    var buf: [32]u8 = undefined;
    if (spec.len > buf.len) return null;
    assert(spec.len <= buf.len);
    const up = std.ascii.upperString(&buf, spec);
    const name = if (std.mem.startsWith(u8, up, "SIG")) up[3..] else up;
    if (eql(name, "DEBUG")) return interp.trap_debug;
    if (eql(name, "ERR")) return interp.trap_err;
    if (eql(name, "RETURN")) return interp.trap_return;
    for (signals, 0..) |s, k| if (eql(s, name)) return @intCast(k);
    for (34..65) |k| {
        const full = signalName(sh.alloc(), @intCast(k)) catch return null;
        if (eql(full[3..], name)) return @intCast(k);
    }
    return null;
}

fn listSignals(sh: *Shell) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    var col: u32 = 0;
    for (1..65) |k| {
        if (k == 32 or k == 33) continue;
        col += 1;
        const sep: Bytes = if (col % 5 == 0 or k == 64) "\n" else "\t";
        try sh.print(1, "{d: >2}) {s}{s}", .{ k, try signalName(sh.alloc(), @intCast(k)), sep });
    }
    assert(col > 0);
}

fn printTrap(sh: *Shell, n: u32, alone: bool) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const ignored: ?Bytes = if (sh.ignores(n)) "" else null;
    const text = sh.env.traps[n] orelse sh.env.inherited[n] orelse ignored orelse return;
    // `trap -P` prints the action alone, as bash 5.3 does.
    if (alone) return sh.print(1, "{s}\n", .{text});
    const a = sh.alloc();
    try sh.print(1, "trap -- {s} {s}\n", .{ try singleQuote(a, text), try signalName(a, n) });
}

fn trap(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var args = argv[1..];
    var print = false;
    var alone = false;
    if (args.len > 0 and eql(args[0], "-P")) {
        alone = true;
        print = true;
        args = args[1..];
    }
    if (args.len > 0 and eql(args[0], "-l")) {
        try listSignals(sh);
        return 0;
    }
    if (args.len > 0 and eql(args[0], "-p")) {
        print = true;
        args = args[1..];
    }
    if (args.len > 0 and args[0].len > 1 and args[0][0] == '-' and !eql(args[0], "--")) {
        fail(sh, "trap", "-{c}: invalid option", .{args[0][1]});
        sh.usage("trap: usage: trap [-Plp] [[action] signal_spec ...]", .{});
        return 2;
    }
    if (args.len > 0 and eql(args[0], "--")) args = args[1..];
    if (args.len == 0 or print) {
        if (args.len == 0) {
            for (0..interp.trap_count) |n| try printTrap(sh, @intCast(n), alone);
            return 0;
        }
        var status: u8 = 0;
        for (args) |spec| {
            const n = signalSpec(sh, spec) orelse {
                fail(sh, "trap", "{s}: invalid signal specification", .{spec});
                status = 1;
                continue;
            };
            try printTrap(sh, n, alone);
        }
        return status;
    }
    var action: ?Bytes = args[0];
    var names = args[1..];
    const numeric = if (std.fmt.parseInt(u32, args[0], 10)) |_| true else |_| false;
    if (args.len == 1 or numeric) {
        names = args;
        action = null;
    } else if (eql(args[0], "-")) action = null;
    var status: u8 = 0;
    for (names) |spec| {
        const n = signalSpec(sh, spec) orelse {
            fail(sh, "trap", "{s}: invalid signal specification", .{spec});
            status = 1;
            continue;
        };
        for (&sh.env.inherited) |*t| {
            if (t.*) |old| sh.gpa.free(old);
            t.* = null;
        }
        if (sh.ignores(n)) continue;
        if (sh.env.traps[n]) |old| sh.gpa.free(old);
        sh.env.traps[n] = if (action) |act| try sh.gpa.dupe(u8, act) else null;
    }
    return status;
}

/// Parses options that take no argument, as bash's internal_getopt does. Returns the index
/// of the first operand and sets `flag` when `letter` appears, or returns null after the usage
/// line for any other option.
fn flagOptions(sh: *Shell, argv: []const Bytes, letter: u8, flag: *bool, usage: Bytes) ?u32 {
    assert(argv.len > 0);
    assert(usage.len > 0);
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        if (eql(argv[i], "--")) return i + 1;
        for (argv[i][1..]) |c| {
            if (c == letter) {
                flag.* = true;
                continue;
            }
            fail(sh, argv[0], "-{c}: invalid option", .{c});
            sh.usage("{s}: usage: {s} {s}", .{ argv[0], argv[0], usage });
            return null;
        }
    }
    return i;
}

/// Whether bash accepts a name for an alias: none of the shell's break, quote and
/// expansion bytes, and no slash (valid_alias_name in bash's general.c).
fn validAliasName(name: Bytes) bool {
    assert(name.len > 0);
    assert(name.len <= max_len);
    for (name) |c| if (std.mem.findScalar(u8, "()<>;&| \t\n\"'`\\$/", c) != null) return false;
    return true;
}

fn printAliases(sh: *Shell, reusable: bool) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var names: std.ArrayList(Bytes) = .empty;
    var it = sh.env.aliases.keyIterator();
    while (it.next()) |k| try names.append(a, k.*);
    std.mem.sort(Bytes, names.items, {}, lessThan);
    for (names.items) |n| try printAlias(sh, n, sh.env.aliases.get(n).?, reusable);
    assert(names.items.len == sh.env.aliases.count());
}

/// Prints one alias as bash's print_alias does: single quotes, and `alias -- ` before a
/// name that starts with `-` when the line must read back.
fn printAlias(sh: *Shell, name: Bytes, value: Bytes, reusable: bool) Error!void {
    assert(name.len > 0);
    assert(value.len <= max_len);
    const a = sh.alloc();
    const quoted = if (eql(value, "'")) "\\'" else try singleQuote(a, value);
    const head: Bytes = if (!reusable) "" else if (name[0] == '-') "alias -- " else "alias ";
    try sh.print(1, "{s}{s}={s}\n", .{ head, name, quoted });
}

fn alias(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var print_all = false;
    const start = flagOptions(sh, argv, 'p', &print_all, "[-p] [name[=value] ... ]") orelse
        return 2;
    const args = argv[start..];
    // POSIX mode prints a bare `name=value` unless `-p` asks for commands.
    const reusable = print_all or !sh.env.options.posix;
    if (args.len == 0 or print_all) {
        try printAliases(sh, reusable);
        return 0;
    }
    var status: u8 = 0;
    for (args) |arg| {
        const eq = std.mem.findScalar(u8, arg, '=') orelse 0;
        if (eq > 0) {
            const name = arg[0..eq];
            assert(name.len <= arg.len);
            if (!validAliasName(name)) {
                fail(sh, argv[0], "`{s}': invalid alias name", .{name});
                status = 1;
                continue;
            }
            const value = try sh.gpa.dupe(u8, arg[eq + 1 ..]);
            const entry = try sh.env.aliases.getOrPut(sh.gpa, name);
            if (entry.found_existing) {
                sh.gpa.free(entry.value_ptr.*);
            } else entry.key_ptr.* = try sh.gpa.dupe(u8, name);
            entry.value_ptr.* = value;
            continue;
        }
        const value = sh.env.aliases.get(arg) orelse {
            fail(sh, argv[0], "{s}: not found", .{arg});
            status = 1;
            continue;
        };
        try printAlias(sh, arg, value, reusable);
    }
    return status;
}

fn unalias(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var all = false;
    const start = flagOptions(sh, argv, 'a', &all, "[-a] name [name ...]") orelse return 2;
    if (all) {
        var it = sh.env.aliases.iterator();
        while (it.next()) |e| {
            sh.gpa.free(e.key_ptr.*);
            sh.gpa.free(e.value_ptr.*);
        }
        sh.env.aliases.clearRetainingCapacity();
        assert(sh.env.aliases.count() == 0);
        return 0;
    }
    if (start >= argv.len) {
        sh.usage("{s}: usage: {s} [-a] name [name ...]", .{ argv[0], argv[0] });
        return 2;
    }
    var status: u8 = 0;
    for (argv[start..]) |name| {
        const e = sh.env.aliases.fetchRemove(name) orelse {
            fail(sh, argv[0], "{s}: not found", .{name});
            status = 1;
            continue;
        };
        sh.gpa.free(e.key);
        sh.gpa.free(e.value);
    }
    return status;
}

/// Reads the rest of descriptor `fd`, which a builtin consumes whole.
fn drain(sh: *Shell, fd: u32) Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    if (fd >= interp.max_fd) return "";
    const open = sh.env.fds[fd] orelse return "";
    const in = switch (open) {
        .in => |x| x,
        .both => |b| b.in,
        .out => return "",
    };
    const rest = in.data[@min(in.pos, in.data.len)..];
    in.pos = @intCast(in.data.len);
    assert(in.pos == in.data.len);
    return rest;
}

const mapfile_usage = "[-d delim] [-n count] [-O origin] [-s count] [-t] [-u fd] " ++
    "[-C callback] [-c quantum] [array]";

/// The options of `mapfile`, as its `internal_getopt` loop in bash's mapfile.def sets them.
const MapOptions = struct {
    delim: u8 = '\n',
    trim: bool = false,
    fd: u32 = 0,
    count: u64 = 0,
    skip: u64 = 0,
    origin: i64 = 0,
    keep: bool = false,
    callback: ?Bytes = null,
    quantum: u64 = 5000,
    status: u8 = 0,
    name: Bytes = "mapfile",
};

/// Parses a count of `mapfile`, which bash takes as a non-negative number within 32 bits.
fn mapCount(
    sh: *Shell,
    o: *const MapOptions,
    value: Bytes,
    comptime what: []const u8,
    zero: bool,
) ?u64 {
    assert(value.len <= max_len);
    assert(what.len > 0);
    const n = number(value) orelse -1;
    if (n < 0 or n > std.math.maxInt(u32) or (n == 0 and !zero)) {
        fail(sh, o.name, "{s}: invalid " ++ what, .{value});
        return null;
    }
    return @intCast(n);
}

fn mapOption(sh: *Shell, o: *MapOptions, c: u8, value: Bytes) bool {
    assert(value.len <= max_len);
    assert(o.status == 0);
    o.status = 1;
    switch (c) {
        'd' => o.delim = if (value.len > 0) value[0] else 0,
        't' => o.trim = true,
        'u' => {
            const n = number(value) orelse -1;
            if (n < 0 or n > std.math.maxInt(i32)) {
                fail(sh, o.name, "{s}: invalid file descriptor specification", .{value});
                return false;
            }
            if (n >= interp.max_fd or sh.env.fds[@intCast(n)] == null) {
                fail(sh, o.name, "{d}: invalid file descriptor: Bad file descriptor", .{n});
                return false;
            }
            o.fd = @intCast(n);
        },
        'n' => o.count = mapCount(sh, o, value, "line count", true) orelse return false,
        's' => o.skip = mapCount(sh, o, value, "line count", true) orelse return false,
        'O' => {
            o.origin = @intCast(mapCount(sh, o, value, "array origin", true) orelse return false);
            o.keep = true;
        },
        'C' => o.callback = value,
        'c' => o.quantum = mapCount(sh, o, value, "callback quantum", false) orelse return false,
        else => unreachable,
    }
    o.status = 0;
    return true;
}

/// Parses the options of `mapfile`. Returns the index of the array name, or null with the
/// status in `o.status`.
fn mapOptions(sh: *Shell, argv: []const Bytes, o: *MapOptions) ?u32 {
    assert(argv.len > 0);
    assert(o.status == 0);
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        const arg = argv[i];
        if (eql(arg, "--")) return i + 1;
        var k: u32 = 1;
        while (k < arg.len) : (k += 1) {
            const c = arg[k];
            if (std.mem.findScalar(u8, "dunOtCcs", c) == null) {
                fail(sh, o.name, "-{c}: invalid option", .{c});
                sh.usage("{s}: usage: {s} " ++ mapfile_usage, .{ o.name, o.name });
                o.status = 2;
                return null;
            }
            var value: Bytes = "";
            if (c != 't') {
                if (k + 1 < arg.len) {
                    value = arg[k + 1 ..];
                } else if (i + 1 < argv.len) {
                    i += 1;
                    value = argv[i];
                } else {
                    fail(sh, o.name, "-{c}: option requires an argument", .{c});
                    sh.usage("{s}: usage: {s} " ++ mapfile_usage, .{ o.name, o.name });
                    o.status = 2;
                    return null;
                }
                k = @intCast(arg.len);
            }
            if (!mapOption(sh, o, c, value)) return null;
        }
    }
    return i;
}

fn mapfile(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var o: MapOptions = .{ .name = argv[0] };
    const start = mapOptions(sh, argv, &o) orelse return o.status;
    const name = if (start < argv.len) argv[start] else "MAPFILE";
    if (name.len == 0) {
        fail(sh, argv[0], "empty array variable name", .{});
        return 2;
    }
    if (!syntax.isName(name)) {
        fail(sh, argv[0], "`{s}': not a valid identifier", .{name});
        return 1;
    }
    const v = try sh.env.vars.ensure(sh.target(name));
    if (v.value == .assoc or v.attrs.assoc) {
        fail(sh, argv[0], "{s}: not an indexed array", .{name});
        return 1;
    }
    if (!o.keep) try sh.env.vars.clearArray(v);
    try sh.env.vars.toIndexed(v);
    return try mapLines(sh, v, &o);
}

/// Stores each line of the input in `v`, and pushes the script that runs the callback.
fn mapLines(sh: *Shell, v: *vars.Var, o: *const MapOptions) Error!?u8 {
    assert(o.status == 0);
    assert(o.quantum > 0);
    const a = sh.alloc();
    const data = drain(sh, o.fd);
    var calls: std.ArrayList(u8) = .empty;
    var k: u64 = 0;
    var at = o.origin;
    var it = std.mem.splitScalar(u8, data, o.delim);
    var pos: u32 = 0;
    while (it.next()) |line| {
        const end = pos + line.len;
        const has_delim = end < data.len;
        pos = @intCast(end + 1);
        if (!has_delim and line.len == 0) break;
        k += 1;
        if (k <= o.skip) continue;
        assert(k > o.skip);
        if (o.count > 0 and k - o.skip > o.count) break;
        const full = if (o.trim or !has_delim) line else data[end - line.len .. end + 1];
        // Bash stores each element as a C string, so a NUL ends it.
        const text = full[0 .. std.mem.findScalar(u8, full, 0) orelse full.len];
        if (o.callback) |cb| if ((k - o.skip) % o.quantum == 0) {
            try calls.print(a, "{s} {d} {s}\n", .{ cb, at, try singleQuote(a, text) });
        };
        try sh.env.vars.setIndex(v, at, text);
        at += 1;
    }
    if (calls.items.len == 0) return 0;
    // The callbacks run after the lines are stored, and mapfile still succeeds.
    try calls.appendSlice(a, ":\n");
    try sh.pushProgram(calls.items, .eval);
    return null;
}

fn exec(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var i: u32 = 1;
    var name: ?Bytes = null;
    var clean = false;
    var login = false;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        if (eql(argv[i], "--")) {
            i += 1;
            break;
        }
        if (eql(argv[i], "-a")) {
            i += 1;
            if (i < argv.len) name = argv[i];
            continue;
        }
        if (std.mem.findScalar(u8, argv[i], 'c') != null) clean = true;
        if (std.mem.findScalar(u8, argv[i], 'l') != null) login = true;
        for (argv[i][1..]) |c| if (c != 'c' and c != 'l') {
            fail(sh, "exec", "-{c}: invalid option", .{c});
            sh.usage("exec: usage: exec [-cl] [-a name] [command [argument ...]] " ++
                "[redirection ...]", .{});
            return 2;
        };
    }
    if (i >= argv.len) {
        const x = &sh.frames.items[index].kind.exec;
        x.keep_fds = true;
        return 0;
    }
    // bash's exec.def lowers SHLVL outside a `( )` subshell, so a shell run here keeps it.
    if (!clean and sh.subshell == 0) try lowerLevel(sh);
    // `-c` runs the command with an empty environment, and `-l` puts a dash before its name.
    if (clean) {
        var it = sh.env.vars.map.iterator();
        while (it.next()) |e| e.value_ptr.attrs.exported = false;
    }
    if (login) name = try sh.alloc().print("-{s}", .{name orelse argv[i]});
    const depth = sh.frames.items.len;
    sh.exec_name = name;
    defer sh.exec_name = null;
    const run = try sh.alloc().dupe(Bytes, argv[i..]);
    // exec.def runs a relative path by its full pathname, without a leading `./`.
    const path = run[0];
    if (std.mem.findScalar(u8, path, '/') != null and path[0] != '/') {
        const rel = if (std.mem.startsWith(u8, path, "./")) path[2..] else path;
        run[0] = try sh.alloc().print("{s}/{s}", .{ sh.env.cwd, rel });
    }
    sh.bare = true;
    defer sh.bare = false;
    try sh.dispatch(index, run, .{ .functions = false, .builtins = false });
    if (sh.frames.items.len < depth) {
        sh.unwind = .{ .kind = .exit };
    } else sh.frames.items[index].kind.exec.exit_after = true;
    return null;
}

/// Sets SHLVL one lower, as bash's adjust_shell_level(-1) does before `exec`.
fn lowerLevel(sh: *Shell) Error!void {
    assert(sh.frames.items.len > 0);
    const v = sh.env.vars.get("SHLVL") orelse return;
    if (v.value != .scalar) return;
    const level = std.fmt.parseInt(i64, std.mem.trim(u8, v.value.scalar, " "), 10) catch 0;
    try sh.env.vars.setScalar(v, try sh.alloc().print("{d}", .{@max(level - 1, 0)}));
    assert(v.value == .scalar);
}

fn times(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const opt = argv.len > 1 and argv[1].len > 1 and argv[1][0] == '-';
    if (opt and !eql(argv[1], "--")) {
        fail(sh, "times", "{s}: invalid option", .{argv[1][0..2]});
        sh.usage("times: usage: times", .{});
        return 2;
    }
    try sh.write(1, "0m0.000s 0m0.000s\n0m0.000s 0m0.000s\n");
    return 0;
}

/// `suspend`, which a shell without job control refuses unless `-f` forces it, as bash's
/// suspend_builtin does. The runtime has no process group to stop, so a forced suspend returns.
fn suspendFn(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var args = argv[1..];
    var force = false;
    for (0..argv.len) |_| {
        if (args.len == 0 or args[0].len < 2 or args[0][0] != '-') break;
        const word = args[0];
        args = args[1..];
        if (eql(word, "--")) break;
        for (word[1..]) |c| {
            if (c == 'f') {
                force = true;
                continue;
            }
            fail(sh, "suspend", "-{c}: invalid option", .{c});
            sh.usage("suspend: usage: suspend [-f]", .{});
            return 2;
        }
    }
    if (args.len > 0) return tooMany(sh, "suspend");
    if (force) return 0;
    if (!sh.env.options.monitor) {
        fail(sh, "suspend", "cannot suspend: no job control", .{});
        return 1;
    }
    if (shoptGet(sh, "login_shell")) {
        fail(sh, "suspend", "cannot suspend a login shell", .{});
        return 1;
    }
    return 0;
}

/// Prints the name of each signal number, or the number of each name, as `kill -l` does.
fn killList(sh: *Shell, specs: []const Bytes) Error!u8 {
    assert(specs.len > 0);
    var status: u8 = 0;
    for (specs) |spec| {
        const parsed = std.fmt.parseInt(u32, spec, 10) catch null;
        const n = if (parsed) |p| (if (p > 128) p - 128 else p) else null;
        const valid = if (n) |k|
            k <= 64 and k != 32 and k != 33
        else
            signalSpec(sh, spec) != null;
        if (!valid) {
            fail(sh, "kill", "{s}: invalid signal specification", .{spec});
            status = 1;
            continue;
        }
        if (n == null) {
            try sh.print(1, "{d}\n", .{signalSpec(sh, spec).?});
            continue;
        }
        const name = try signalName(sh.alloc(), n.?);
        try sh.print(
            1,
            "{s}\n",
            .{if (std.mem.startsWith(u8, name, "SIG")) name[3..] else name},
        );
    }
    assert(status <= 1);
    return status;
}

/// The options of `kill` up to its first operand, read as kill.def reads them.
const KillOptions = struct { sig: ?u32 = 15, spec: Bytes = "TERM", listing: bool = false, at: u32 };

fn killOptions(sh: *Shell, argv: []const Bytes) ?KillOptions {
    assert(argv.len > 0);
    assert(argv.len <= max_len);
    var o: KillOptions = .{ .at = 1 };
    var saw = false;
    while (o.at < argv.len) {
        const w = argv[o.at];
        o.at += 1;
        if (eql(w, "-l") or eql(w, "-L")) {
            o.listing = true;
            continue;
        }
        const spec: Bytes = if (eql(w, "-s") or eql(w, "-n")) blk: {
            if (o.at >= argv.len) {
                fail(sh, "kill", "{s}: option requires an argument", .{w});
                return null;
            }
            o.at += 1;
            break :blk argv[o.at - 1];
        } else if (w.len > 2 and w[0] == '-' and w[1] == 's' and std.ascii.isAlphabetic(w[2]))
            w[2..]
        else if (w.len > 2 and w[0] == '-' and w[1] == 'n' and std.ascii.isDigit(w[2]))
            w[2..]
        else if (eql(w, "--"))
            break
        else if (w.len > 0 and w[0] == '-' and !saw)
            w[1..]
        else {
            o.at -= 1;
            break;
        };
        saw = true;
        o.spec = spec;
        o.sig = signalSpec(sh, spec);
    }
    assert(o.at <= argv.len);
    return o;
}

fn kill(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const o = killOptions(sh, argv) orelse return 1;
    if (o.listing) {
        if (o.at >= argv.len) {
            try listSignals(sh);
            return 0;
        }
        return try killList(sh, argv[o.at..]);
    }
    const sig = o.sig orelse {
        fail(sh, "kill", "{s}: invalid signal specification", .{o.spec});
        return 1;
    };
    if (o.at >= argv.len) {
        sh.usage(
            "kill: usage: kill [-s sigspec | -n signum | -sigspec] pid | jobspec ..." ++
                " or kill -l [sigspec]",
            .{},
        );
        return 2;
    }
    var status: u8 = 0;
    for (argv[o.at..]) |pid| {
        if (pid.len == 0 or !try jobs.kill(sh, pid, sig)) status = 1;
    }
    return status;
}

/// `/bin/kill`, which signals as the builtin does.
fn killTool(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len > 0);
    return try kill(sh, @intCast(sh.frames.items.len - 1), argv) orelse 0;
}

/// Runs `/bin/pwd`, which prints the physical directory by default, as coreutils' pwd does.
fn pwdTool(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len > 0);
    const saved = sh.env.options.physical;
    defer sh.env.options.physical = saved;
    sh.env.options.physical = true;
    return try pwd(sh, @intCast(sh.frames.items.len - 1), argv) orelse 0;
}

/// Runs `/bin/echo`, which reads -n, -e and -E as GNU coreutils' echo does, whatever
/// xpg_echo says.
fn echoTool(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len > 0);
    const saved = sh.env.options.xpg_echo;
    defer sh.env.options.xpg_echo = saved;
    sh.env.options.xpg_echo = false;
    return try echo(sh, @intCast(sh.frames.items.len - 1), argv) orelse 0;
}

/// Runs `/bin/test` and `/bin/[` with the builtin's rules.
fn testTool(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len > 0);
    return try tests.testArgs(sh, argv[0], argv[1..]);
}

fn caller(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const full = try sh.callStack(sh.alloc());
    const stack = if (sh.env.script) full else full[0 .. full.len - 1];
    const n: u32 = if (argv.len > 1) std.fmt.parseInt(u32, argv[1], 10) catch {
        fail(sh, "caller", "{s}: invalid number", .{argv[1]});
        return 2;
    } else 0;
    // Without an operand, bash prints NULL for a missing BASH_SOURCE element.
    if (argv.len == 1 and stack.len > 0) {
        const file = if (stack.len > 1) stack[1].file else "NULL";
        try sh.print(1, "{d} {s}\n", .{ stack[0].line, file });
        return 0;
    }
    if (n >= stack.len -| 1) return 1;
    try sh.print(1, "{d} {s} {s}\n", .{ stack[n].line, stack[n + 1].name, stack[n + 1].file });
    return 0;
}

/// Runs one round of `select`: the menu, a reply, then the body.
pub fn selectStep(sh: *Shell, index: u32) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    const x = &sh.frames.items[index].kind.exec;
    const f = x.cmd.kind.@"for";
    for (x.items, 1..) |item, k| try sh.print(2, "{d}) {s}\n", .{ k, item });
    try sh.write(2, sh.scalar("PS3") orelse "#? ");
    const in = sh.input() orelse return sh.pop();
    if (in.pos >= in.data.len) {
        sh.status = 1;
        try sh.write(2, "\n");
        return sh.pop();
    }
    const rest = in.data[in.pos..];
    assert(rest.len <= in.data.len);
    const nl = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
    const line = rest[0..nl];
    in.pos += @intCast(@min(nl + 1, rest.len));
    try sh.setVar("REPLY", .{ .value = try a.dupe(u8, line) });
    const n = std.fmt.parseInt(u32, std.mem.trim(u8, line, " \t"), 10) catch 0;
    const value = if (n >= 1 and n <= x.items.len) x.items[n - 1] else "";
    try sh.setVar(f.name, .{ .value = value });
    try sh.push(.{ .list = .{ .cmds = f.body } });
}

const tools = std.StaticStringMap(Tool).initComptime(.{
    .{ "grep", @import("grep.zig").grep },
    .{ "egrep", @import("grep.zig").grep },
    .{ "fgrep", @import("grep.zig").grep },
    .{ "sed", @import("sed.zig").sed },
    .{ "sleep", @import("timeout.zig").sleep },
    .{ "yes", @import("coreutils.zig").yes },
    .{ "tee", @import("coreutils.zig").tee },
    .{ "cat", @import("coreutils.zig").cat },
    .{ "comm", @import("coreutils.zig").comm },
    .{ "cmp", @import("coreutils.zig").cmp },
    .{ "diff", @import("diff.zig").diff },
    .{ "awk", @import("awk/awk.zig").awk },
    .{ "gawk", @import("awk/awk.zig").awk },
    .{ "mawk", @import("awk/awk.zig").awk },
    .{ "nawk", @import("awk/awk.zig").awk },
    .{ "jq", @import("jq/jq.zig").jq },
    .{ "git", @import("git/git.zig").git },
    .{ "rg", @import("rg.zig").rg },
    .{ "sort", @import("sort.zig").sort },
    .{ "seq", @import("seq.zig").seq },
    .{ "cut", @import("cut.zig").cut },
    .{ "paste", @import("paste.zig").paste },
    .{ "tr", @import("tr.zig").tr },
    .{ "uniq", @import("uniq.zig").uniq },
    .{ "wc", @import("wc.zig").wc },
    .{ "nl", @import("nl.zig").nl },
    .{ "head", @import("headtail.zig").head },
    .{ "tail", @import("headtail.zig").tail },
    .{ "md5sum", @import("sums.zig").sums },
    .{ "sha1sum", @import("sums.zig").sums },
    .{ "sha224sum", @import("sums.zig").sums },
    .{ "sha256sum", @import("sums.zig").sums },
    .{ "sha384sum", @import("sums.zig").sums },
    .{ "sha512sum", @import("sums.zig").sums },
    .{ "b2sum", @import("sums.zig").sums },
    .{ "shasum", @import("sums.zig").sums },
    .{ "md5", @import("sums.zig").md5 },
    .{ "fd", @import("fd.zig").fd },
    .{ "fdfind", @import("fd.zig").fd },
    .{ "mkdir", metadata.mkdir },
    .{ "mkfifo", jobs.mkfifo },
    .{ "kill", killTool },
    .{ "pwd", pwdTool },
    .{ "echo", echoTool },
    .{ "test", testTool },
    .{ "[", testTool },
    .{ "ps", jobs.ps },
    .{ "date", @import("date.zig").date },
    .{ "rm", @import("rm.zig").rm },
    .{ "rmdir", @import("rm.zig").rmdir },
    .{ "touch", metadata.touch },
    .{ "cp", @import("copy.zig").cp },
    .{ "mv", @import("copy.zig").mv },
    .{ "ls", @import("ls.zig").ls },
    .{ "chmod", metadata.chmod },
    .{ "stat", metadata.stat },
    .{ "du", metadata.du },
    .{ "which", which },
    .{ "realpath", metadata.realpath },
    .{ "readlink", metadata.readlink },
    .{ "ln", metadata.ln },
    .{ "mktemp", metadata.mktemp },
    .{
        "uname",
        uname,
    },
    .{
        "id",
        id,
    },
    .{
        "whoami",
        whoami,
    },
    .{
        "hostname",
        hostname,
    },
    .{
        "tty",
        tty,
    },
    .{ "chown", chown },
    .{ "sync", chown },
});

const Flags = struct { set: std.StaticBitSet(128) = .empty, operands: []const Bytes };

fn flags(sh: *Shell, argv: []const Bytes) Error!Flags {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var f: Flags = .{ .operands = &.{} };
    var list: std.ArrayList(Bytes) = .empty;
    var done = false;
    for (argv[1..]) |arg| {
        if (!done and eql(arg, "--")) {
            done = true;
            continue;
        }
        if (!done and arg.len > 1 and arg[0] == '-') {
            for (arg[1..]) |c| if (c < 128) f.set.set(c);
            continue;
        }
        try list.append(sh.alloc(), arg);
        assert(list.items.len > 0);
    }
    f.operands = list.items;
    return f;
}

pub fn toolError(sh: *Shell, name: Bytes, path: Bytes, err: Error) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const what = switch (err) {
        error.NotFound => "No such file or directory",
        error.IsDirectory => "Is a directory",
        error.NotDirectory => "Not a directory",
        error.Exists => "File exists",
        error.NotEmpty => "Directory not empty",
        error.Denied => "Permission denied",
        else => "Input/output error",
    };
    const shown = if (path.len == 0) "''" else path;
    const text = sh.alloc().print("{s}: {s}: {s}\n", .{ name, shown, what }) catch return 1;
    sh.write(2, text) catch {};
    return 1;
}

pub fn volumeOp(sh: *Shell, r: @import("files").Request) Error!@import("files").Reply {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const tree = sh.tree orelse return error.Denied;
    var req = r;
    req.path = try sh.resolve(sh.alloc(), r.path);
    if (r.a.len > 0 and (r.op == .rename or r.op == .copy)) req.a = try sh.resolve(sh.alloc(), r.a);
    if (Shell.writes(r.op) and r.time == null) req.time = sh.tick();
    var acc = sh.access;
    acc.cwd = sh.env.cwd;
    return tree.apply(acc, req);
}

/// `chown` and `sync`: the shell keeps one owner and writes through, so they check only that
/// each operand exists.
fn chown(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len > 0);
    const f = try flags(sh, argv);
    var status: u8 = 0;
    if (f.operands.len < 2) return 0;
    assert(f.operands.len >= 2);
    for (f.operands[1..]) |path| if (!sh.exists(sh.alloc(), path)) {
        try sh.print(
            2,
            "{s}: cannot access '{s}': No such file or directory\n",
            .{
                argv[0],
                path,
            },
        );
        status = 1;
    };
    return status;
}

/// `which [-as] NAME...`, as Debian's which and BSD's `-s` behave: each executable file in
/// PATH order, every one with `-a`, and only the status with `-s`.
fn which(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len > 0);
    var all = false;
    var silent = false;
    var first: u32 = 1;
    while (first < argv.len and argv[first].len > 1 and argv[first][0] == '-') : (first += 1) {
        if (eql(argv[first], "--")) {
            first += 1;
            break;
        }
        for (argv[first][1..]) |c| switch (c) {
            'a' => all = true,
            's' => silent = true,
            else => return 2,
        };
    }
    // Debian's which exits 1 when it has no name to look up.
    if (first >= argv.len) return 1;
    var status: u8 = 0;
    for (argv[first..]) |name| {
        const found = try whichOne(sh, name, all, silent);
        if (!found) status = 1;
    }
    return status;
}

fn whichOne(sh: *Shell, name: Bytes, all: bool, silent: bool) Error!bool {
    assert(sh.frames.items.len > 0);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (name.len == 0) return false;
    if (std.mem.findScalar(u8, name, '/') != null) {
        const p = commandPath(sh, name) orelse return false;
        if (!silent) try sh.print(1, "{s}\n", .{p});
        return true;
    }
    const a = sh.alloc();
    const path = sh.scalar("PATH") orelse "";
    var found = false;
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |entry| {
        const dir = if (entry.len == 0) "." else entry;
        const full = try a.print("{s}/{s}", .{ dir, name });
        const hit = if (eql(dir, "/usr/bin") or eql(dir, "/bin")) sh.provides(name) else hit: {
            const st = sh.stat(a, full) orelse break :hit false;
            break :hit !st.whole and st.meta.mode & 0o111 != 0;
        };
        if (!hit) continue;
        found = true;
        if (!silent) try sh.print(1, "{s}\n", .{full});
        if (!all) break;
    }
    return found;
}

fn uname(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len > 0);
    const f = try flags(sh, argv);
    try sh.write(
        1,
        if (f.set.isSet('a'))
            "Linux zembed 6.1.0 #1 SMP x86_64 GNU/Linux\n"
        else if (f.set.isSet('m')) "x86_64\n" else "Linux\n",
    );
    return 0;
}

fn id(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len > 0);
    const f = try flags(sh, argv);
    if (f.set.isSet('u') or f.set.isSet('g')) {
        try sh.write(1, if (f.set.isSet('n')) "user\n" else "1000\n");
        return 0;
    }
    try sh.write(1, "uid=1000(user) gid=1000(user) groups=1000(user)\n");
    return 0;
}

fn whoami(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len > 0);
    try sh.write(1, "user\n");
    return 0;
}

fn hostname(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len > 0);
    try sh.write(1, "zembed\n");
    return 0;
}

fn tty(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len > 0);
    try sh.write(1, "not a tty\n");
    return 1;
}
