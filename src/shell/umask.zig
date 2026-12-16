//! The `umask` builtin: an octal or symbolic mode, `-S` to print it as symbols and `-p` to
//! print it as a command. bash 5.3's builtins/umask.def (umask_builtin,
//! parse_symbolic_mode) and builtins/common.c (read_octal).
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

/// The permission bits of each class: user, group and other.
const all: u32 = 0o777;
const read_bits: u32 = 0o444;
const write_bits: u32 = 0o222;
const exec_bits: u32 = 0o111;

fn report(sh: *Shell, comptime fmt: Bytes, args: anytype) void {
    assert(fmt.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const message = sh.alloc().print(fmt, args) catch return;
    sh.report("umask: {s}", .{message});
}

/// The `umask` builtin.
pub fn umask(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var symbolic = false;
    var command = false;
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-') : (i += 1) {
        if (std.mem.eql(u8, argv[i], "--")) {
            i += 1;
            break;
        }
        for (argv[i][1..]) |c| switch (c) {
            'S' => symbolic = true,
            'p' => command = true,
            else => {
                report(sh, "-{c}: invalid option", .{c});
                sh.usage("umask: usage: umask [-p] [-S] [mode]", .{});
                return 2;
            },
        };
    }
    if (i >= argv.len) {
        if (command) try sh.print(1, "umask{s} ", .{if (symbolic) " -S" else ""});
        if (symbolic) return try show(sh, sh.env.umask);
        try sh.print(1, "{o:0>4}\n", .{sh.env.umask});
        return 0;
    }
    const mode = argv[i];
    const value = if (mode.len > 0 and std.ascii.isDigit(mode[0])) octal(mode) orelse {
        report(sh, "{s}: octal number out of range", .{mode});
        return 1;
    } else all & ~(parse(sh, mode, ~sh.env.umask & all) orelse return 1);
    sh.env.umask = value;
    if (symbolic) return try show(sh, value);
    return 0;
}

/// Prints a mask as the permissions it leaves: `u=rwx,g=rx,o=rx`.
fn show(sh: *Shell, mask: u32) Error!u8 {
    assert(mask <= 0o7777);
    assert(sh.frames.items.len <= interp.max_frames);
    var text: [24]u8 = undefined;
    var n: u32 = 0;
    for ("ugo", 0..) |who, k| {
        if (k > 0) {
            text[n] = ',';
            n += 1;
        }
        text[n] = who;
        text[n + 1] = '=';
        n += 2;
        const shift: u5 = @intCast(6 - 3 * k);
        for ("rwx", 0..) |c, b| {
            const bit = @as(u32, 4) >> @intCast(b);
            if ((mask >> shift) & bit != 0) continue;
            text[n] = c;
            n += 1;
        }
    }
    try sh.print(1, "{s}\n", .{text[0..n]});
    return 0;
}

/// Reads an octal mask of at most 07777. Returns null for any other text.
fn octal(text: Bytes) ?u32 {
    assert(text.len > 0);
    assert(std.ascii.isDigit(text[0]));
    var value: u32 = 0;
    for (text) |c| {
        if (c < '0' or c > '7') return null;
        value = value * 8 + (c - '0');
        if (value > 0o7777) return null;
    }
    return value;
}

/// The permissions class `who` holds in `bits`, copied to every class.
fn copy(bits: u32, shift: u5) u32 {
    assert(bits <= 0o7777);
    assert(shift <= 6);
    const r: u32 = if ((bits >> shift) & 4 != 0) read_bits else 0;
    const w: u32 = if ((bits >> shift) & 2 != 0) write_bits else 0;
    const x: u32 = if ((bits >> shift) & 1 != 0) exec_bits else 0;
    return r | w | x;
}

/// Applies a symbolic mode to the permissions `initial`. Returns null after reporting an
/// error, as bash's `parse_symbolic_mode` does.
fn parse(sh: *Shell, mode: Bytes, initial: u32) ?u32 {
    assert(mode.len <= std.math.maxInt(u32));
    assert(initial <= all);
    var bits = initial;
    var s: u32 = 0;
    // Each pass reads at least one byte, the operator, so the loops end within the mode.
    while (s <= mode.len) {
        var who: u32 = 0;
        while (s < mode.len and std.mem.findScalar(u8, "agou", mode[s]) != null) : (s += 1) {
            who |= switch (mode[s]) {
                'u' => 0o700,
                'g' => 0o070,
                'o' => 0o007,
                else => all,
            };
        }
        if (who == 0) who = all;
        while (s <= mode.len) {
            const op: u8 = if (s < mode.len) mode[s] else 0;
            s += 1;
            if (op != '+' and op != '-' and op != '=') {
                report(sh, "`{c}': invalid symbolic mode operator", .{op});
                return null;
            }
            var perm: u32 = 0;
            const actions = "rwxXstugo";
            while (s < mode.len and std.mem.findScalar(u8, actions, mode[s]) != null) : (s += 1) {
                perm = switch (mode[s]) {
                    'u' => copy(initial, 6),
                    'g' => copy(initial, 3),
                    'o' => copy(initial, 0),
                    'r' => perm | read_bits,
                    'w' => perm | write_bits,
                    'x' => perm | exec_bits,
                    'X' => if (initial & exec_bits != 0) perm | exec_bits else perm,
                    's' => perm | 0o6000,
                    else => perm | 0o1000,
                };
            }
            perm &= who;
            switch (op) {
                '+' => bits |= perm,
                '-' => bits &= ~perm,
                else => bits = (bits & ~who) | perm,
            }
            if (s >= mode.len) return bits & all;
            if (mode[s] == ',') break;
            if (mode[s] == '+' or mode[s] == '-' or mode[s] == '=') continue;
            report(sh, "`{c}': invalid symbolic mode character", .{mode[s]});
            return null;
        }
        s += 1;
    }
    return bits & all;
}
