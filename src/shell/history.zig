//! The command history: what the shell records from the lines it reads, the `history` and
//! `fc` builtins, history expansion, and the history file. bash 5.3 Reference Manual,
//! chapter 9, "Using History Interactively".
//!
//! The list lives in the shell for its whole life and holds at most `max_entries` lines,
//! dropping the oldest, as `HISTSIZE` bounds bash's list.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const glob = @import("glob.zig");
const clock = @import("clock.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

/// The most lines the list holds.
pub const max_entries = 1 << 12;

/// The history list: its lines, the number of the first, and the lines the session added.
pub const List = struct {
    lines: std.ArrayList([]u8) = .empty,
    base: u32 = 1,
    /// The lines the shell added since the history file last took them, as bash's
    /// history_lines_this_session counts them. Lines read from a file do not count.
    session: u32 = 0,
    /// The number of lines the history file held when the shell loaded it.
    loaded: u32 = 0,
    /// The lines of the history file the list has read or written, which `-n` skips.
    in_file: u32 = 0,
    /// Whether the line the shell read last went into the list, as bash's
    /// hist_last_line_added records, so `fc` skips the current line only when it is there.
    last_added: bool = false,

    pub fn deinit(list: *List, gpa: Allocator) void {
        for (list.lines.items) |l| gpa.free(l);
        list.lines.deinit(gpa);
        list.* = .{};
    }
};

fn control(sh: *Shell, word: Bytes) bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const value = sh.scalar("HISTCONTROL") orelse return false;
    var it = std.mem.splitScalar(u8, value, ':');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, word)) return true;
        if (std.mem.eql(u8, part, "ignoreboth") and !std.mem.eql(u8, word, "erasedups")) {
            return true;
        }
    }
    return false;
}

fn ignored(sh: *Shell, line: Bytes) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const value = sh.scalar("HISTIGNORE") orelse return false;
    var it = std.mem.splitScalar(u8, value, ':');
    while (it.next()) |text| {
        if (text.len == 0) continue;
        assert(text.len != 0);
        if (std.mem.eql(u8, text, "&")) {
            const items = sh.history.lines.items;
            if (items.len > 0 and std.mem.eql(u8, items[items.len - 1], line)) return true;
            continue;
        }
        const pattern = try glob.compile(sh.alloc(), text, null, sh.env.options.extglob);
        if (try glob.matches(sh.alloc(), pattern, line, false)) return true;
    }
    return false;
}

/// Adds a line the shell read, unless HISTCONTROL or HISTIGNORE leaves it out.
pub fn record(sh: *Shell, line: Bytes) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const list = &sh.history;
    if (line.len == 0) return;
    assert(line.len != 0);
    list.last_added = false;
    if (control(sh, "ignorespace") and line[0] == ' ') return;
    const items = list.lines.items;
    if (control(sh, "ignoredups") and items.len > 0 and std.mem.eql(u8, items[items.len - 1], line))
        return;
    if (try ignored(sh, line)) return;
    if (control(sh, "erasedups")) {
        var k: u32 = 0;
        while (k < list.lines.items.len) {
            if (std.mem.eql(u8, list.lines.items[k], line)) {
                sh.gpa.free(list.lines.orderedRemove(k));
            } else k += 1;
        }
    }
    try add(sh, line);
    list.session +|= 1;
    list.last_added = true;
}

/// The number of lines before the current one, which bash's fc counts as last_hist.
fn before(sh: *Shell) u32 {
    assert(sh.frames.items.len <= interp.max_frames);
    const n: u32 = @intCast(sh.history.lines.items.len);
    assert(n <= max_entries);
    return if (sh.history.last_added and n > 0) n - 1 else n;
}

fn add(sh: *Shell, line: Bytes) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    const list = &sh.history;
    if (list.lines.items.len >= max_entries) {
        sh.gpa.free(list.lines.orderedRemove(0));
        list.base += 1;
    }
    try list.lines.append(sh.gpa, try sh.gpa.dupe(u8, line));
    assert(list.lines.items.len <= max_entries);
    trim(sh);
}

/// Reads the history file into the list, skipping its timestamp lines.
pub fn load(sh: *Shell) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    if (sh.history.lines.items.len > 0) return;
    assert(sh.history.lines.items.len <= 0);
    const path = sh.scalar("HISTFILE") orelse return;
    if (path.len == 0) return;
    const data = sh.readPath(sh.alloc(), path) catch return;
    var it = std.mem.splitScalar(u8, data, '\n');
    var count: u32 = 0;
    while (it.next()) |line| {
        if (line.len == 0 and it.peek() == null) break;
        if (line.len > 1 and line[0] == '#' and std.ascii.isDigit(line[1])) continue;
        try add(sh, line);
        count += 1;
    }
    sh.history.loaded = count;
    sh.history.session = 0;
    assert(sh.history.lines.items.len <= max_entries);
}

/// Saves the session's lines to the history file as an exiting shell does: it appends them,
/// or under `shopt -u histappend` rewrites the file when the list holds fewer.
pub fn save(sh: *Shell, append: bool) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    if (!sh.env.options.history) return;
    const path = sh.scalar("HISTFILE") orelse return;
    if (path.len == 0) return;
    // bash's maybe_save_shell_history rewrites the file when the session added more lines
    // than the list holds, and otherwise appends them.
    if (sh.history.session == 0) return;
    if (sh.history.session > sh.history.lines.items.len and !append) {
        try writeAll(sh, path);
        sh.history.session = 0;
    } else try appendNew(sh, path);
    try sizeFile(sh);
}

/// Keeps the last HISTFILESIZE lines of the history file, as bash's sv_histsize does when
/// HISTFILESIZE changes and after the shell writes the file.
pub fn sizeFile(sh: *Shell) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const text = sh.scalar("HISTFILESIZE") orelse return;
    const size = std.fmt.parseInt(u32, text, 10) catch return;
    const path = sh.scalar("HISTFILE") orelse return;
    if (path.len == 0) return;
    const data = sh.readPath(sh.alloc(), path) catch return;
    const ends: u32 = @intCast(std.mem.countScalar(u8, data, '\n'));
    const lines = ends + @intFromBool(data.len > 0 and data[data.len - 1] != '\n');
    if (lines <= size) return;
    var at: u32 = 0;
    for (0..lines - size) |_| {
        at = @intCast((std.mem.findScalarPos(u8, data, at, '\n') orelse data.len) + 1);
    }
    assert(at <= data.len);
    _ = sh.fileOp(.put, path, data[at..]) catch {};
}

fn writeAll(sh: *Shell, path: Bytes) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var out: std.ArrayList(u8) = .empty;
    const a = sh.alloc();
    for (sh.history.lines.items) |l| {
        try out.appendSlice(a, l);
        try out.append(a, '\n');
    }
    _ = sh.fileOp(.put, path, out.items) catch {};
}

/// Appends the last lines the session added to the history file, as bash's
/// maybe_append_history does for `history -a`.
fn appendNew(sh: *Shell, path: Bytes) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    var out: std.ArrayList(u8) = .empty;
    const a = sh.alloc();
    const items = sh.history.lines.items;
    const from = items.len - @min(sh.history.session, items.len);
    for (items[from..]) |l| {
        try out.appendSlice(a, l);
        assert(out.items.len >= l.len);
        try out.append(a, '\n');
    }
    if (out.items.len > 0) {
        const old = sh.readPath(a, path) catch "";
        const whole = try std.mem.concat(a, u8, &.{ old, out.items });
        _ = sh.fileOp(.put, path, whole) catch {};
    }
    sh.history.session = 0;
}

/// What `history` reads from its arguments.
const Request = struct {
    clear: bool = false,
    delete: ?Bytes = null,
    file_op: u8 = 0,
    file: ?Bytes = null,
    store: bool = false,
    expand: bool = false,
    conflict: bool = false,
    rest: []const Bytes = &.{},
};

fn usage(sh: *Shell) void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    sh.usage(
        "history: usage: history [-c] [-d offset] [n] or history -anrw [filename] or " ++
            "history -ps arg [arg...]",
        .{},
    );
}

/// A parsed `history` command line, or the status of its usage error.
const Parsed = union(enum) { ok: Request, fail: u8 };

fn parse(sh: *Shell, argv: []const Bytes) Parsed {
    assert(sh.frames.items.len <= interp.max_frames);
    var r: Request = .{};
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;
        var k: u32 = 1;
        while (k < arg.len) : (k += 1) switch (arg[k]) {
            'c' => r.clear = true,
            's' => r.store = true,
            'p' => r.expand = true,
            'a', 'n', 'r', 'w' => {
                if (r.file_op != 0 and r.file_op != arg[k]) r.conflict = true;
                r.file_op = arg[k];
            },
            'd' => {
                if (k + 1 < arg.len) {
                    r.delete = arg[k + 1 ..];
                    k = @intCast(arg.len);
                } else if (i + 1 < argv.len and std.mem.eql(u8, argv[i + 1], "--")) {
                    i += 1;
                } else if (i + 1 < argv.len) {
                    i += 1;
                    r.delete = argv[i];
                } else {
                    sh.report("history: -d: option requires an argument", .{});
                    usage(sh);
                    return .{ .fail = 2 };
                }
            },
            else => {
                if (arg[1] == '-') {
                    sh.report("history: {s}: invalid option", .{arg});
                } else sh.report("history: -{c}: invalid option", .{arg[k]});
                usage(sh);
                return .{ .fail = 2 };
            },
        };
    }
    if (r.conflict) {
        sh.report("history: cannot use more than one of -anrw", .{});
        return .{ .fail = 1 };
    }
    r.rest = argv[@min(i, argv.len)..];
    assert(i <= argv.len + 1);
    return .{ .ok = r };
}

/// The `history` builtin.
pub fn builtin(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    const r = switch (parse(sh, argv)) {
        .ok => |r| r,
        .fail => |status| return status,
    };
    if (r.store) return try store(sh, r.rest, r.clear);
    if (r.expand) {
        for (r.rest) |arg| try sh.print(1, "{s}\n", .{try expandLine(sh, arg) orelse arg});
        return 0;
    }
    if (r.clear) {
        for (sh.history.lines.items) |l| sh.gpa.free(l);
        sh.history.lines.clearRetainingCapacity();
        assert(sh.history.lines.items.len == 0);
        sh.history.session = 0;
        if (r.file_op == 0) return 0;
    }
    if (r.delete) |offset| return try delete(sh, offset);
    if (r.file_op != 0) return try fileOp(sh, r);
    return try printList(sh, r.rest);
}

fn store(sh: *Shell, rest: []const Bytes, clear: bool) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    if (clear) {
        for (sh.history.lines.items) |l| sh.gpa.free(l);
        sh.history.lines.clearRetainingCapacity();
        return 0;
    }
    const items = sh.history.lines.items;
    if (items.len > 0) {
        sh.gpa.free(sh.history.lines.pop().?);
        sh.history.session -|= 1;
    }
    if (rest.len == 0) return 0;
    try add(sh, try std.mem.join(sh.alloc(), " ", rest));
    sh.history.session +|= 1;
    assert(sh.history.lines.items.len > 0);
    return 0;
}

fn number(sh: *Shell, text: Bytes) ?i64 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    return std.fmt.parseInt(i64, text, 10) catch null;
}

fn delete(sh: *Shell, offset: Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const items = sh.history.lines.items;
    const base: i64 = sh.history.base;
    const count: i64 = @intCast(items.len);
    if (std.mem.findScalar(u8, offset, '-')) |dash| if (dash > 0) {
        const lo = number(sh, offset[0..dash]) orelse return badOffset(sh, offset);
        const hi = number(sh, offset[dash + 1 ..]) orelse return badOffset(sh, offset);
        if (lo < base or hi >= base + count or lo > hi) return badOffset(sh, offset);
        var n = hi;
        while (n >= lo) : (n -= 1) removeAt(sh, @intCast(n - base));
        return 0;
    };
    const n = number(sh, offset) orelse return badOffset(sh, offset);
    const at = if (n < 0) count + n else n - base;
    if (at < 0 or at >= count) return badOffset(sh, offset);
    removeAt(sh, @intCast(at));
    return 0;
}

fn removeAt(sh: *Shell, at: u32) void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(at < sh.history.lines.items.len);
    sh.gpa.free(sh.history.lines.orderedRemove(at));
    sh.history.session -|= 1;
}

fn badOffset(sh: *Shell, offset: Bytes) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    sh.report("history: {s}: history position out of range", .{offset});
    return 1;
}

fn fileOp(sh: *Shell, r: Request) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const path = if (r.rest.len > 0) r.rest[0] else sh.scalar("HISTFILE") orelse "";
    if (path.len == 0) return 0;
    assert(path.len != 0);
    switch (r.file_op) {
        'w' => try writeAll(sh, path),
        'a' => try appendNew(sh, path),
        'r', 'n' => {
            const data = sh.readPath(sh.alloc(), path) catch return 1;
            var it = std.mem.splitScalar(u8, data, '\n');
            var n: u32 = 0;
            while (it.next()) |line| {
                if (line.len == 0 and it.peek() == null) break;
                n += 1;
                if (r.file_op == 'n' and n <= sh.history.in_file) continue;
                try add(sh, line);
                // `history -n` counts the new lines as the session's (history.def).
                if (r.file_op == 'n') sh.history.session +|= 1;
            }
            sh.history.in_file = n;
        },
        else => unreachable,
    }
    return 0;
}

/// Drops the oldest lines past HISTSIZE, as bash's stifle_history does.
pub fn trim(sh: *Shell) void {
    assert(sh.frames.items.len <= interp.max_frames);
    const text = sh.scalar("HISTSIZE") orelse return;
    const size = std.fmt.parseInt(u32, text, 10) catch return;
    const list = &sh.history;
    while (list.lines.items.len > size) {
        sh.gpa.free(list.lines.orderedRemove(0));
        list.base += 1;
    }
    assert(list.lines.items.len <= size);
}

fn printList(sh: *Shell, rest: []const Bytes) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    trim(sh);
    const items = sh.history.lines.items;
    var from: u32 = 0;
    if (rest.len > 1) {
        // bash's no_args drops the rest of the line after its message.
        sh.report("history: too many arguments", .{});
        sh.status = 2;
        sh.unwind = .{ .kind = .discard };
        return null;
    }
    if (rest.len == 1) {
        const n = std.fmt.parseInt(u32, rest[0], 10) catch {
            sh.report("history: {s}: numeric argument required", .{rest[0]});
            return 2;
        };
        from = @intCast(items.len -| n);
    }
    // HISTTIMEFORMAT stamps each entry with its time, which is the shell's clock here.
    var stamp: std.ArrayList(u8) = .empty;
    if (sh.scalar("HISTTIMEFORMAT")) |fmt| {
        const now = @divFloor(sh.clockNow(), std.time.ns_per_s);
        try clock.strftime(sh.alloc(), &stamp, fmt, now);
    }
    for (items[from..], from..) |line, k| {
        try sh.print(1, "{d: >5}  {s}{s}\n", .{ sh.history.base + k, stamp.items, line });
    }
    return 0;
}

/// The event a history designator names, or null when none matches.
fn event(sh: *Shell, spec: Bytes) ?Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const items = sh.history.lines.items;
    if (items.len == 0) return null;
    assert(items.len != 0);
    if (std.mem.eql(u8, spec, "!")) return items[items.len - 1];
    if (std.fmt.parseInt(i64, spec, 10)) |n| {
        const count: i64 = @intCast(items.len);
        const at = if (n < 0) count + n else n - sh.history.base;
        if (at < 0 or at >= count) return null;
        return items[@intCast(at)];
    } else |_| {}
    var k = items.len;
    while (k > 0) {
        k -= 1;
        if (std.mem.startsWith(u8, items[k], spec)) return items[k];
    }
    return null;
}

/// Expands history designators in a line: `!!`, `!N`, `!-N` and `!PREFIX`. Returns null
/// when the line has none, and error.Expansion after a failed event.
pub fn expandLine(sh: *Shell, line: Bytes) Error!?Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    if (std.mem.findScalar(u8, line, '!') == null) return null;
    const a = sh.alloc();
    var out: std.ArrayList(u8) = .empty;
    var changed = false;
    var quote = false;
    var i: u32 = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == '\'') quote = !quote;
        const next: u8 = if (i + 1 < line.len) line[i + 1] else 0;
        const open = !quote and c == '!' and next != 0 and next != ' ' and next != '=' and
            next != '(' and next != '\t';
        if (!open) {
            try out.append(a, c);
            assert(out.items.len > 0);
            i += 1;
            continue;
        }
        var j = i + 1;
        if (next == '!') j += 1 else {
            if (line[j] == '-') j += 1;
            while (j < line.len and !std.ascii.isWhitespace(line[j]) and line[j] != ';') j += 1;
        }
        const spec = line[i + 1 .. j];
        const found = event(sh, spec) orelse {
            sh.report("{s}: event not found", .{line[i..j]});
            return error.Expansion;
        };
        try out.appendSlice(a, found);
        changed = true;
        i = j;
    }
    assert(i == line.len);
    return if (changed) out.items else null;
}

/// The `fc` builtin: lists history lines with `-l`, prints them with `-ln`, and reruns
/// one with `-s`.
pub fn fc(sh: *Shell, index: u32, argv: []const Bytes) Error!?u8 {
    assert(argv.len > 0);
    assert(index < sh.frames.items.len);
    var listing = false;
    var numbers = true;
    var reverse = false;
    var i: u32 = 1;
    while (i < argv.len and argv[i].len > 1 and argv[i][0] == '-' and
        !std.ascii.isDigit(argv[i][1])) : (i += 1)
    {
        for (argv[i][1..]) |c| switch (c) {
            'l' => listing = true,
            'n' => numbers = false,
            'r' => reverse = true,
            's' => return rerun(sh, argv[i + 1 ..]),
            else => {
                sh.report("fc: -{c}: invalid option", .{c});
                sh.usage("fc: usage: fc [-e ename] [-lnr] [first] [last] or " ++
                    "fc -s [pat=rep] [command]", .{});
                return 2;
            },
        };
    }
    if (!listing) return 1;
    return try fcList(sh, argv[i..], numbers, reverse);
}

fn fcList(sh: *Shell, rest: []const Bytes, numbers: bool, reverse: bool) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const all = sh.history.lines.items;
    const items = all[0..before(sh)];
    if (items.len == 0) return 0;
    assert(items.len <= all.len);
    const count: i64 = @intCast(items.len);
    const base: i64 = sh.history.base;
    var lo: i64 = @max(0, count - 16);
    var hi: i64 = count - 1;
    if (rest.len > 0) {
        lo = position(sh, rest[0], count) orelse return 1;
        hi = if (rest.len > 1) position(sh, rest[1], count) orelse return 1 else count - 1;
    }
    var backward = reverse;
    // A range given backward lists newest first, with `-r` or without (fc.def).
    if (lo > hi) {
        std.mem.swap(i64, &lo, &hi);
        backward = true;
    }
    lo = std.math.clamp(lo, 0, count - 1);
    hi = std.math.clamp(hi, 0, count - 1);
    var k = lo;
    for (0..items.len) |_| {
        if (k > hi) break;
        const at: u32 = @intCast(if (backward) hi - (k - lo) else k);
        if (numbers) {
            try sh.print(1, "{d}\t {s}\n", .{ base + @as(i64, @intCast(at)), items[at] });
        } else try sh.print(1, "\t {s}\n", .{items[at]});
        k += 1;
    }
    return 0;
}

/// The index an `fc` operand names among the lines before the current one: a number, an
/// offset back from the current line, or the newest line that starts with a prefix.
fn position(sh: *Shell, text: Bytes, count: i64) ?i64 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(count > 0);
    if (std.fmt.parseInt(i64, text, 10)) |n| {
        if (n <= 0) return count + @min(n, -1);
        return n - sh.history.base;
    } else |_| {}
    const items = sh.history.lines.items;
    var k: i64 = count;
    while (k > 0) {
        k -= 1;
        if (std.mem.startsWith(u8, items[@intCast(k)], text)) return k;
    }
    return null;
}

fn rerun(sh: *Shell, rest: []const Bytes) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const items = sh.history.lines.items;
    const count: i64 = before(sh);
    if (count == 0) return 1;
    assert(count <= items.len);
    var k: u32 = 0;
    var from: Bytes = "";
    var to: Bytes = "";
    if (rest.len > 0 and std.mem.findScalar(u8, rest[0], '=') != null) {
        const eq = std.mem.findScalar(u8, rest[0], '=').?;
        from = rest[0][0..eq];
        to = rest[0][eq + 1 ..];
        k = 1;
    }
    const at = if (k < rest.len) position(sh, rest[k], count) orelse {
        sh.report("fc: no command found", .{});
        return 1;
    } else count - 1;
    if (at < 0 or at >= count) return 1;
    var line: Bytes = items[@intCast(at)];
    if (from.len > 0) line = try std.mem.replaceOwned(u8, sh.alloc(), line, from, to);
    const copy = try sh.alloc().dupe(u8, line);
    sh.gpa.free(sh.history.lines.pop().?);
    try add(sh, copy);
    try sh.print(2, "{s}\n", .{copy});
    try sh.pushProgram(copy, .eval);
    return null;
}
