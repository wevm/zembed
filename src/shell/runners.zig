//! The commands that run another command: `env`, `nice`, `nohup` and `stdbuf`, as GNU
//! coreutils 9.4 behaves. GNU coreutils manual, "Modified command invocation".
//!
//! Each one writes its command as a shell script that runs in a subshell, so the changes it
//! makes to the environment and the directory end with the command. The command runs
//! through `command`, which skips functions as an exec does.
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

fn eql(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

fn fail(sh: *Shell, name: Bytes, comptime fmt: []const u8, args: anytype) void {
    assert(sh.frames.items.len <= interp.max_frames);
    const text = sh.alloc().print("{s}: " ++ fmt ++ "\n", .{name} ++ args) catch return;
    sh.write(2, text) catch {};
    assert(text.len > name.len);
}

fn tryHelp(sh: *Shell, name: Bytes, status: u8) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(name.len > 0);
    const text = sh.alloc().print("Try '{s} --help' for more information.\n", .{name}) catch
        return status;
    sh.write(2, text) catch {};
    return status;
}

/// Appends `command 'NAME' 'ARG'...` and starts the script in a subshell.
fn run(sh: *Shell, s: *std.ArrayList(u8), command: []const Bytes, bare: bool) Error!?u8 {
    assert(command.len > 0);
    const a = sh.alloc();
    // An environment without `_` runs the program through `exec`, which passes none.
    try s.appendSlice(a, if (bare) "exec " else "command ");
    for (command) |arg| {
        try s.appendSlice(a, try builtins.shellQuote(a, arg));
        try s.append(a, ' ');
    }
    try s.appendSlice(a, ")\n");
    try sh.pushProgram(s.items, .eval);
    assert(s.items.len > command.len);
    return null;
}

/// Runs `nohup`: the command runs as it is, since no descriptor is a terminal.
pub fn nohup(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var k: u32 = 1;
    if (k < argv.len and eql(argv[k], "--")) k += 1;
    if (k >= argv.len) {
        fail(sh, "nohup", "missing operand", .{});
        return tryHelp(sh, "nohup", 125);
    }
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(sh.alloc(), "( ");
    return run(sh, &s, argv[k..], false);
}

/// Runs `nice` and `stdbuf`, whose effects the shell does not model. `nice` alone prints
/// the niceness, 0.
pub fn nice(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const stdbuf = eql(argv[0], "stdbuf");
    var k: u32 = 1;
    while (k < argv.len and argv[k].len > 1 and argv[k][0] == '-') : (k += 1) {
        if (eql(argv[k], "--")) {
            k += 1;
            break;
        }
        const takes = eql(argv[k], "-n") or (stdbuf and argv[k].len == 2);
        if (takes) k += 1;
    }
    if (k >= argv.len) {
        if (!stdbuf) {
            try sh.write(1, "0\n");
            return 0;
        }
        fail(sh, "stdbuf", "missing operand", .{});
        return tryHelp(sh, "stdbuf", 125);
    }
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(sh.alloc(), "( ");
    return run(sh, &s, argv[k..], false);
}

/// What `env` changes before its command runs.
const Env = struct {
    clear: bool = false,
    nul: bool = false,
    chdir: ?Bytes = null,
    unsets: std.ArrayList(Bytes) = .empty,
    assigns: std.ArrayList(Bytes) = .empty,
    command: []const Bytes = &.{},
};

/// Runs `env`: prints the environment, or runs a command in a changed one.
pub fn env(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const a = sh.alloc();
    var e: Env = .{};
    if (try envArgs(sh, argv, &e)) |status| return status;
    if (e.command.len == 0) {
        if (e.chdir != null) {
            fail(sh, "env", "must specify command with --chdir (-C)", .{});
            return tryHelp(sh, "env", 125);
        }
        try printEnv(sh, e);
        return 0;
    }
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(a, "( ");
    if (e.clear) {
        var it = sh.env.vars.map.iterator();
        while (it.next()) |v| if (v.value_ptr.attrs.exported) {
            try s.print(a, "unset -v {s}; ", .{v.key_ptr.*});
        };
    }
    for (e.unsets.items) |name|
        try s.print(a, "unset -v {s}; ", .{try builtins.shellQuote(a, name)});
    var path_set = !e.clear;
    for (e.assigns.items) |item| {
        if (std.mem.startsWith(u8, item, "PATH=")) path_set = true;
        try s.print(a, "export {s}; ", .{try builtins.shellQuote(a, item)});
    }
    if (e.chdir) |dir| {
        const message = try a.print(
            "env: cannot change directory to '{s}': No such file or directory",
            .{dir},
        );
        try s.print(a, "cd -- {s} 2>/dev/null || {{ printf '%s\\n' {s} >&2; exit 125; }}; ", .{
            try builtins.shellQuote(a, dir),
            try builtins.shellQuote(a, message),
        });
    }
    var command = try a.dupe(Bytes, e.command);
    // With PATH unset, the C library searches its default path.
    const bare = std.mem.findScalar(u8, command[0], '/') == null;
    if (!path_set and bare and builtins.provided(command[0]))
        command[0] = try a.print("/usr/bin/{s}", .{command[0]});
    var drops = e.clear;
    for (e.unsets.items) |name| drops = drops or eql(name, "_");
    return run(sh, &s, command, drops);
}

fn printEnv(sh: *Shell, e: Env) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var out: std.ArrayList(u8) = .empty;
    const end: u8 = if (e.nul) 0 else '\n';
    if (!e.clear) {
        for (try sh.programEnv(a)) |v| {
            const name = v.name;
            var dropped = false;
            for (e.unsets.items) |u| dropped = dropped or eql(u, name);
            for (e.assigns.items) |item| {
                const same = std.mem.startsWith(u8, item, name) and item.len > name.len;
                dropped = dropped or (same and item[name.len] == '=');
            }
            if (dropped) continue;
            try out.print(a, "{s}={s}", .{ name, v.value });
            try out.append(a, end);
            assert(out.items.len > 0);
        }
    }
    for (e.assigns.items) |item| {
        try out.appendSlice(a, item);
        try out.append(a, end);
    }
    if (!e.clear) try exportedFunctions(sh, &out, end);
    try sh.write(1, out.items);
    assert(out.items.len >= e.assigns.items.len);
}

/// Lists each exported function as bash passes it to a child: `BASH_FUNC_NAME%%=() {...}`.
fn exportedFunctions(sh: *Shell, out: *std.ArrayList(u8), end: u8) Error!void {
    assert(out.items.len <= max_len);
    const a = sh.alloc();
    var it = sh.env.functions.iterator();
    while (it.next()) |f| if (f.value_ptr.exported) {
        const text = try @import("print.zig").function(a, f.key_ptr.*, f.value_ptr.body);
        const brace = std.mem.findScalar(u8, text, '{') orelse 0;
        try out.print(a, "BASH_FUNC_{s}%%=() {s}", .{ f.key_ptr.*, text[brace..] });
        try out.append(a, end);
        assert(out.items.len > 0);
    };
}

/// Reads env's options, assignments and command. `-S` words take the place of the option.
fn envArgs(sh: *Shell, argv: []const Bytes, e: *Env) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    const a = sh.alloc();
    var words: std.ArrayList(Bytes) = .empty;
    try words.appendSlice(a, argv[1..]);
    var k: u32 = 0;
    for (0..4096) |_| {
        if (k >= words.items.len) break;
        assert(k < words.items.len);
        const w = words.items[k];
        if (eql(w, "--")) {
            k += 1;
            break;
        }
        if (eql(w, "-") or eql(w, "-i") or eql(w, "--ignore-environment")) {
            e.clear = true;
        } else if (eql(w, "-0") or eql(w, "--null")) {
            e.nul = true;
        } else if (eql(w, "-v") or eql(w, "--debug")) {
            // The trace GNU env writes for -v goes to standard error, which is not modeled.
        } else if (w.len > 1 and w[0] == '-') {
            const letter: u8 = if (w[1] == '-') longLetter(w) else w[1];
            if (letter == 0 or std.mem.findScalar(u8, "uCS", letter) == null) {
                fail(sh, "env", "invalid option -- '{s}'", .{w[1..]});
                return tryHelp(sh, "env", 125);
            }
            const value = attached(w) orelse blk: {
                k += 1;
                if (k >= words.items.len) {
                    fail(sh, "env", "option requires an argument -- '{c}'", .{letter});
                    return tryHelp(sh, "env", 125);
                }
                break :blk words.items[k];
            };
            switch (letter) {
                'u' => try e.unsets.append(a, value),
                'C' => e.chdir = value,
                else => {
                    const split = try splitString(sh, value);
                    try words.replaceRange(a, k, 1, split);
                    continue;
                },
            }
        } else break;
        k += 1;
    }
    while (k < words.items.len and assignment(words.items[k])) : (k += 1)
        try e.assigns.append(a, words.items[k]);
    e.command = words.items[k..];
    return null;
}

fn longLetter(w: Bytes) u8 {
    assert(w.len <= max_len);
    assert(w.len > 1);
    if (std.mem.startsWith(u8, w, "--unset")) return 'u';
    if (std.mem.startsWith(u8, w, "--chdir")) return 'C';
    if (std.mem.startsWith(u8, w, "--split-string")) return 'S';
    return 0;
}

fn attached(w: Bytes) ?Bytes {
    assert(w.len <= max_len);
    assert(w.len > 1);
    if (w[1] == '-') return if (std.mem.findScalar(u8, w, '=')) |eq| w[eq + 1 ..] else null;
    return if (w.len > 2) w[2..] else null;
}

fn assignment(w: Bytes) bool {
    assert(w.len <= max_len);
    const eq = std.mem.findScalar(u8, w, '=') orelse return false;
    return eq > 0;
}

/// Splits an `-S` string into words: blanks separate, quotes group, backslashes escape,
/// `${NAME}` expands, `#` at a word's start begins a comment, and `\c` ends the string.
fn splitString(sh: *Shell, text: Bytes) Error![]const Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    var words: std.ArrayList(Bytes) = .empty;
    var cur: std.ArrayList(u8) = .empty;
    var has = false;
    var quote: u8 = 0;
    var i: u32 = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (quote == '\'' and c != '\'') {
            try cur.append(a, c);
            assert(cur.items.len > 0);
            continue;
        }
        if (quote == 0 and (c == ' ' or c == '\t' or c == '\n')) {
            if (has) try words.append(a, try cur.toOwnedSlice(a));
            has = false;
            continue;
        }
        if (quote == 0 and c == '#' and !has) break;
        has = true;
        if (c == '\'' or c == '"') {
            quote = if (quote == c) 0 else if (quote == 0) c else quote;
            if (quote != 0 and quote != c) try cur.append(a, c);
            continue;
        }
        if (c == '$' and i + 1 < text.len and text[i + 1] == '{') {
            const close = std.mem.findScalarPos(u8, text, i, '}') orelse text.len;
            try cur.appendSlice(a, sh.scalar(text[i + 2 .. close]) orelse "");
            i = @intCast(close);
            continue;
        }
        if (c != '\\' or i + 1 >= text.len) {
            try cur.append(a, c);
            continue;
        }
        i += 1;
        if (text[i] == 'c') break;
        try cur.append(a, switch (text[i]) {
            '_' => ' ',
            't' => '\t',
            'n' => '\n',
            'r' => '\r',
            'f' => 12,
            'v' => 11,
            else => text[i],
        });
    }
    if (has) try words.append(a, cur.items);
    assert(i <= text.len);
    return words.items;
}
