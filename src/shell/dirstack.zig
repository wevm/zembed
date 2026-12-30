//! The directory stack builtins `pushd`, `popd` and `dirs`, as bash 5.3's
//! builtins/pushd.def runs them. The stack holds the directories below the working
//! directory, the last one on top, and the working directory acts as entry 0.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);

fn eql(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

/// The number after a `+` or `-`, as bash's valid_number reads it.
fn count(word: Bytes) ?i64 {
    assert(word.len > 0);
    assert(word[0] == '+' or word[0] == '-');
    return std.fmt.parseInt(i64, word[1..], 10) catch null;
}

fn usage(sh: *Shell, name: Bytes) u8 {
    assert(name.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const text: Bytes = if (eql(name, "pushd"))
        "pushd [-n] [+N | -N | dir]"
    else if (eql(name, "popd")) "popd [-n] [+N | -N]" else "dirs [-clpv] [+N] [-N]";
    sh.usage("{s}: usage: {s}", .{ name, text });
    return 2;
}

/// Reports an index past the stack, or an empty stack.
fn rangeError(sh: *Shell, name: Bytes, word: Bytes) u8 {
    assert(name.len > 0);
    assert(word.len <= max_len);
    if (sh.env.dirs.items.len == 0) {
        builtins.fail(sh, name, "directory stack empty", .{});
    } else builtins.fail(sh, name, "{s}: directory stack index out of range", .{word});
    return 1;
}

/// Changes to a directory the stack holds, as bash's cd_to_string does.
fn change(sh: *Shell, name: Bytes, dir: Bytes) Error!bool {
    assert(name.len > 0);
    assert(dir.len <= max_len);
    const a = sh.alloc();
    const full = try sh.resolve(a, dir);
    if (!sh.isDir(a, full)) {
        builtins.fail(sh, name, "{s}: No such file or directory", .{dir});
        return false;
    }
    try builtins.setPwd(sh, full);
    return true;
}

/// Rotates the stack `n` times: the working directory goes below the rest, and the
/// entry on top becomes the working directory.
fn rotate(sh: *Shell, n: u32, cd: bool) Error!u8 {
    const list = &sh.env.dirs;
    assert(n <= list.items.len);
    assert(sh.env.cwd.len > 0);
    var temp = try sh.alloc().dupe(u8, sh.env.cwd);
    for (0..n) |_| {
        const top = list.pop().?;
        try list.insert(sh.gpa, 0, try sh.gpa.dupe(u8, temp));
        temp = try sh.alloc().dupe(u8, top);
        sh.gpa.free(top);
    }
    if (!cd) return 0;
    if (!try change(sh, "pushd", temp)) return 1;
    try print(sh, .{});
    return 0;
}

/// `pushd [-n] [+N | -N | dir]`.
pub fn pushd(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const list = &sh.env.dirs;
    var i: u32 = 1;
    if (i < argv.len and eql(argv[i], "--")) i += 1;
    const skipped = i > 1;
    if (i == argv.len) return try swap(sh);
    var cd = true;
    var turn: ?u32 = null;
    while (!skipped and i < argv.len) : (i += 1) {
        const w = argv[i];
        if (eql(w, "-n")) {
            cd = false;
        } else if (eql(w, "--")) {
            i += 1;
            break;
        } else if (eql(w, "-")) {
            break;
        } else if (w.len > 0 and (w[0] == '+' or w[0] == '-')) {
            var n = count(w) orelse {
                builtins.fail(sh, "pushd", "{s}: invalid number", .{w});
                return usage(sh, "pushd");
            };
            if (w[0] == '-') n = @as(i64, @intCast(list.items.len)) -| n;
            if (n < 0 or n > list.items.len) return rangeError(sh, "pushd", w);
            turn = @intCast(n);
        } else break;
    }
    if (turn) |n| return try rotate(sh, n, cd);
    if (i >= argv.len) return 0;
    // bash refuses a second directory, though `-n` reads only the first.
    if (cd and i + 1 < argv.len) {
        builtins.fail(sh, "pushd", "too many arguments", .{});
        return 1;
    }
    const dir = argv[i];
    const saved = try sh.gpa.dupe(u8, if (cd) sh.env.cwd else dir);
    if (cd and !try change(sh, "pushd", dir)) {
        sh.gpa.free(saved);
        return 1;
    }
    try list.append(sh.gpa, saved);
    try print(sh, .{});
    return 0;
}

/// `pushd` alone: swaps the working directory and the top of the stack.
fn swap(sh: *Shell) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    const list = &sh.env.dirs;
    if (list.items.len == 0) {
        builtins.fail(sh, "pushd", "no other directory", .{});
        return 1;
    }
    assert(list.items.len > 0);
    const top = list.items[list.items.len - 1];
    const target = try sh.alloc().dupe(u8, top);
    sh.gpa.free(top);
    list.items[list.items.len - 1] = try sh.gpa.dupe(u8, sh.env.cwd);
    if (!try change(sh, "pushd", target)) return 1;
    try print(sh, .{});
    return 0;
}

/// `popd [-n] [+N | -N]`.
pub fn popd(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const list = &sh.env.dirs;
    var cd = true;
    var which: i64 = 0;
    var plus = true;
    var word: Bytes = "";
    for (argv[1..]) |w| {
        if (eql(w, "-n")) {
            cd = false;
        } else if (eql(w, "--")) {
            break;
        } else if (w.len > 0 and (w[0] == '+' or w[0] == '-')) {
            which = count(w) orelse {
                builtins.fail(sh, "popd", "{s}: invalid number", .{w});
                return usage(sh, "popd");
            };
            plus = w[0] == '+';
            word = w;
        } else if (w.len > 0) {
            builtins.fail(sh, "popd", "{s}: invalid argument", .{w});
            return usage(sh, "popd");
        } else break;
    }
    const size: i64 = @intCast(list.items.len);
    if (which > size or which < -size or (size == 0 and which == 0)) {
        return rangeError(sh, "popd", word);
    }
    if ((plus and which == 0) or (!plus and which == size)) {
        if (cd and !try change(sh, "popd", list.items[list.items.len - 1])) return 1;
        sh.gpa.free(list.pop().?);
    } else {
        const at = if (plus) size - which else which;
        if (at < 0 or at > size) return rangeError(sh, "popd", word);
        sh.gpa.free(list.orderedRemove(@intCast(at)));
    }
    try print(sh, .{});
    return 0;
}

const View = struct { long: bool = false, lines: bool = false, numbered: bool = false };

/// Writes the stack as `dirs` prints it: the working directory, then the stack from its top.
fn print(sh: *Shell, view: View) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    const list = sh.env.dirs.items;
    assert(list.len <= max_len);
    const a = sh.alloc();
    var out: std.ArrayList(u8) = .empty;
    if (view.numbered) try out.print(a, "{d:>2}  ", .{0});
    try out.appendSlice(a, entry(sh, sh.env.cwd, view.long));
    var k = list.len;
    while (k > 0) : (k -= 1) {
        const text = entry(sh, list[k - 1], view.long);
        if (view.numbered) {
            try out.print(a, "\n{d:>2}  {s}", .{ list.len - k + 1, text });
        } else try out.print(a, "{s}{s}", .{ if (view.lines) "\n" else " ", text });
    }
    try out.append(a, '\n');
    try sh.write(1, out.items);
}

/// The stack as DIRSTACK holds it: the working directory, then the stack from its top.
pub fn entries(sh: *Shell, a: std.mem.Allocator) Error![]const Bytes {
    const stack = sh.env.dirs.items;
    assert(stack.len <= max_len);
    var out: std.ArrayList(Bytes) = .empty;
    try out.append(a, sh.env.cwd);
    var k = stack.len;
    while (k > 0) : (k -= 1) try out.append(a, stack[k - 1]);
    assert(out.items.len == stack.len + 1);
    return out.items;
}

/// A directory with the home directory as `~`, unless `long` holds.
fn entry(sh: *Shell, dir: Bytes, long: bool) Bytes {
    assert(dir.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    if (long) return dir;
    const home = sh.scalar("HOME") orelse return dir;
    if (home.len == 0 or !std.mem.startsWith(u8, dir, home)) return dir;
    if (dir.len > home.len and dir[home.len] != '/') return dir;
    return std.mem.concat(sh.alloc(), u8, &.{ "~", dir[home.len..] }) catch dir;
}

/// `dirs [-clpv] [+N] [-N]`.
pub fn dirs(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var view: View = .{};
    var clear = false;
    var pick: ?struct { at: i64, word: Bytes } = null;
    for (argv[1..]) |w| {
        if (eql(w, "-l")) view.long = true else if (eql(w, "-c")) clear = true else if (eql(
            w,
            "-v",
        )) view.numbered = true else if (eql(w, "-p")) view.lines = true else if (eql(w, "--")) {
            break;
        } else if (w.len > 0 and (w[0] == '+' or w[0] == '-')) {
            const n = count(w) orelse {
                builtins.fail(sh, "dirs", "{s}: invalid number", .{w});
                return usage(sh, "dirs");
            };
            pick = .{ .at = position(sh, n, w[0] == '+'), .word = w[1..] };
        } else {
            builtins.fail(sh, "dirs", "{s}: invalid option", .{w});
            return usage(sh, "dirs");
        }
    }
    if (clear) {
        for (sh.env.dirs.items) |d| sh.gpa.free(d);
        sh.env.dirs.clearRetainingCapacity();
        return 0;
    }
    const p = pick orelse {
        try print(sh, view);
        return 0;
    };
    return try printOne(sh, view, p.at, p.word);
}

/// The display position `dirs +N` or `-N` names: 0 for the working directory, then the
/// stack from its top. Negative when out of range.
fn position(sh: *Shell, n: i64, plus: bool) i64 {
    assert(sh.env.dirs.items.len <= max_len);
    const size: i64 = @intCast(sh.env.dirs.items.len);
    assert(size >= 0);
    if (n < 0 or n > size) return -1;
    return if (plus) n else size - n;
}

fn printOne(sh: *Shell, view: View, at: i64, word: Bytes) Error!u8 {
    assert(word.len <= max_len);
    const list = sh.env.dirs.items;
    assert(list.len <= max_len);
    if (at < 0) return rangeError(sh, "dirs", word);
    const dir = if (at == 0) sh.env.cwd else list[list.len - @as(usize, @intCast(at))];
    const text = entry(sh, dir, view.long);
    // A signed number of a set width prints its sign.
    const index: u64 = @intCast(at);
    if (view.numbered) try sh.print(1, "{d:>2}  {s}\n", .{ index, text }) else {
        try sh.print(1, "{s}\n", .{text});
    }
    return 0;
}
