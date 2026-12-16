//! Prompt strings, as bash 5.3 decodes them (`decode_prompt_string` in parse.y): the
//! backslash escapes of PS1 and `${var@P}`, before the expansion that the `promptvars`
//! option enables.
//!
//! With `promptvars` on, an escape whose value comes from the shell (`\w`, `\u`) quotes the
//! characters a double-quoted string treats specially, and `\$` keeps a backslash, so the
//! expansion that follows leaves those values as they are.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const interp = @import("interp.zig");
const clock = @import("clock.zig");
const jobs = @import("jobs.zig");
const Shell = interp.Shell;

pub const Options = struct {
    /// Whether expansion follows, so values need quoting.
    promptvars: bool,
    /// Whether line editing is on, so `\[` and `\]` mark invisible text for readline.
    editing: bool,
};

/// Decodes the escapes of a prompt string. The result lives in `a`.
pub fn decode(sh: *Shell, a: Allocator, raw: Bytes, options: Options) Allocator.Error!Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    var out: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (c != '\\' or i + 1 >= raw.len) {
            try out.append(a, c);
            assert(out.items.len > 0);
            continue;
        }
        i += 1;
        const d = raw[i];
        if (d >= '0' and d <= '7') {
            var v: u32 = 0;
            var k: u32 = 0;
            while (k < 3 and i + k < raw.len and raw[i + k] >= '0' and raw[i + k] <= '7') : (k += 1)
                v = v * 8 + (raw[i + k] - '0');
            try out.append(a, @truncate(v));
            i += k - 1;
            continue;
        }
        if (d == 'D' and i + 1 < raw.len and raw[i + 1] == '{') {
            const close = std.mem.findScalarPos(u8, raw, i + 2, '}') orelse {
                try out.appendSlice(a, "\\D");
                continue;
            };
            const fmt = raw[i + 2 .. close];
            try clock.strftime(a, &out, if (fmt.len == 0) "%H:%M:%S" else fmt, 0);
            i = @intCast(close);
            continue;
        }
        try escape(sh, a, &out, d, options);
    }
    assert(out.items.len <= raw.len * 4096 + 16);
    return out.items;
}

fn escape(
    sh: *Shell,
    a: Allocator,
    out: *std.ArrayList(u8),
    d: u8,
    options: Options,
) Allocator.Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    switch (d) {
        'a' => try out.append(a, 7),
        'e' => try out.append(a, 0x1b),
        'n' => try out.append(a, '\n'),
        'r' => try out.append(a, '\r'),
        '\\' => try out.append(a, '\\'),
        '$' => try out.appendSlice(a, if (options.promptvars) "\\$" else "$"),
        '[' => if (options.editing) try out.append(a, 1),
        ']' => if (options.editing) try out.append(a, 2),
        'v' => try out.appendSlice(a, "5.3"),
        'V' => try out.appendSlice(a, "5.3.9"),
        'j' => try out.print(a, "{d}", .{jobs.count(sh)}),
        'l' => try out.appendSlice(a, "tty"),
        '#' => try out.print(a, "{d}", .{sh.env.commands}),
        '!' => {
            const n = sh.history.base + sh.history.lines.items.len;
            try out.print(a, "{d}", .{if (sh.env.options.history) n else 1});
        },
        'd' => try clock.strftime(a, out, "%a %b %d", 0),
        't' => try clock.strftime(a, out, "%H:%M:%S", 0),
        'T' => try clock.strftime(a, out, "%I:%M:%S", 0),
        '@' => try clock.strftime(a, out, "%I:%M %p", 0),
        'A' => try clock.strftime(a, out, "%H:%M", 0),
        's', 'u', 'h', 'H', 'w', 'W' => try quoted(a, out, try value(sh, a, d), options),
        else => try out.appendSlice(a, &.{ '\\', d }),
    }
}

/// The text of an escape that names shell state.
fn value(sh: *Shell, a: Allocator, d: u8) Allocator.Error!Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    switch (d) {
        's' => return std.fs.path.basename(sh.env.arg0),
        'u' => return sh.scalar("USER") orelse "user",
        'h' => return "zembed",
        'H' => return "zembed",
        'w', 'W' => {
            const cwd = sh.env.cwd;
            const home = sh.scalar("HOME") orelse "";
            const tilde = home.len > 0 and std.mem.startsWith(u8, cwd, home) and
                (cwd.len == home.len or cwd[home.len] == '/');
            if (d == 'W') {
                if (tilde and cwd.len == home.len) return "~";
                if (std.mem.eql(u8, cwd, "/")) return "/";
                return std.fs.path.basename(cwd);
            }
            if (tilde) return std.mem.concat(a, u8, &.{ "~", cwd[home.len..] });
            return cwd;
        },
        else => unreachable,
    }
}

fn quoted(a: Allocator, out: *std.ArrayList(u8), s: Bytes, options: Options) !void {
    assert(s.len <= max_len);
    for (s) |c| {
        const special = c == '$' or c == '`' or c == '\\' or c == '"';
        if (options.promptvars and special) try out.append(a, '\\');
        try out.append(a, c);
        assert(out.items.len > 0);
    }
}
