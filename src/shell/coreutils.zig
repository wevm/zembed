//! Small GNU coreutils 9.4 commands that read standard input or write without end: `yes`
//! and `tee`. GNU coreutils manual, "yes invocation" and "tee invocation".
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const jobs = @import("jobs.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

/// The most bytes `yes` writes to a target other than a pipeline's pipe, whose own bound
/// ends a writer that no reader drains.
const max_yes = 64 << 20;

/// Writes its operands, or `y`, one line at a time until the pipe closes. A pipe that
/// closes ends it with SIGPIPE's status, as the shell's pipes report. On a pipeline's pipe it
/// parks once the pipe holds enough unread, and goes on when the reader drains it.
pub fn yes(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    const a = sh.alloc();
    const from = sh.unpark(yes) orelse interp.Resume{ .tool = yes, .argv = argv };
    const line = if (argv.len > 1) try std.mem.join(a, " ", argv[1..]) else "y";
    var chunk: std.ArrayList(u8) = .empty;
    while (chunk.items.len < 4096) {
        try chunk.appendSlice(a, line);
        assert(chunk.items.len >= line.len);
        try chunk.append(a, '\n');
    }
    const bounded = !jobs.writesStage(sh, 1);
    var written = from.offset;
    while (!bounded or written < max_yes) {
        try sh.write(1, chunk.items);
        written += chunk.items.len;
        if (sh.signal == 13) return 141;
        if (jobs.writeBlocks(sh)) {
            sh.parking = .{ .tool = yes, .argv = argv, .offset = written };
            return 0;
        }
    }
    assert(written >= max_yes);
    return 0;
}

/// Copies standard input to standard output and to each file. A file that cannot open
/// reports an error, and the others still receive the input.
pub fn tee(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    const a = sh.alloc();
    var append = false;
    var paths: std.ArrayList(Bytes) = .empty;
    var done = false;
    for (argv[1..]) |arg| {
        if (!done and std.mem.eql(u8, arg, "--")) {
            done = true;
        } else if (!done and std.mem.startsWith(u8, arg, "--")) {
            if (std.mem.eql(u8, arg, "--append")) append = true;
        } else if (!done and arg.len > 1 and arg[0] == '-') {
            if (std.mem.findScalar(u8, arg, 'a') != null) append = true;
        } else try paths.append(a, arg);
    }
    const data = sh.takeInput();
    var status: u8 = 0;
    for (paths.items) |path| {
        sh.writePath(path, data, append) catch |e| {
            status = builtins.toolError(sh, "tee", path, e);
        };
    }
    try sh.write(1, data);
    assert(status <= 1);
    return status;
}

fn usage(sh: *Shell, name: Bytes, comptime fmt: []const u8, args: anytype, status: u8) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    const text = a.print("{s}: " ++ fmt ++ "\nTry '{s} --help' for more information.\n", .{name} ++
        args ++ .{name}) catch return status;
    sh.write(2, text) catch {};
    assert(text.len > name.len);
    return status;
}

/// Reads a file operand, where `-` is standard input.
fn input(sh: *Shell, name: Bytes, path: Bytes) ?Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(name.len > 0);
    if (std.mem.eql(u8, path, "-")) return sh.takeInput();
    return sh.readPath(sh.alloc(), path) catch |e| {
        _ = builtins.toolError(sh, name, path, e);
        return null;
    };
}

fn lines(sh: *Shell, data: Bytes, delim: u8) Error![]const Bytes {
    assert(sh.frames.items.len <= interp.max_frames);
    var list: std.ArrayList(Bytes) = .empty;
    var it = std.mem.splitScalar(u8, data, delim);
    while (it.next()) |line| {
        if (it.peek() == null and line.len == 0) break;
        try list.append(sh.alloc(), line);
        assert(list.items.len > 0);
    }
    assert(list.items.len <= data.len + 1);
    return list.items;
}

const Comm = struct {
    show: [3]bool = .{ true, true, true },
    delim: Bytes = "\t",
    total: bool = false,
    check: ?bool = null,
    end: u8 = '\n',
    files: [2]Bytes = .{ "", "" },
    /// BSD's -i compares lines without case, as the BSD goldens record.
    fold: bool = false,
};

fn order(o: Comm, x: Bytes, y: Bytes) std.math.Order {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    if (!o.fold) return std.mem.order(u8, x, y);
    for (0..@min(x.len, y.len)) |k| {
        const p = std.ascii.toLower(x[k]);
        const q = std.ascii.toLower(y[k]);
        if (p != q) return std.math.order(p, q);
    }
    return std.math.order(x.len, y.len);
}

/// Compares two sorted files line by line and prints three columns: lines only in the
/// first, lines only in the second, and lines in both.
pub fn comm(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    var o: Comm = .{};
    if (try commArgs(sh, argv, &o)) |status| return status;
    const one = try lines(sh, input(sh, "comm", o.files[0]) orelse return 1, o.end);
    const two = try lines(sh, input(sh, "comm", o.files[1]) orelse return 1, o.end);
    var out: std.ArrayList(u8) = .empty;
    var counts = [3]u64{ 0, 0, 0 };
    var i: u32 = 0;
    var j: u32 = 0;
    var unpaired = false;
    var disorder = [2]bool{ false, false };
    while (i < one.len or j < two.len) {
        const ord: std.math.Order = if (i >= one.len) .gt else if (j >= two.len)
            .lt
        else
            order(o, one[i], two[j]);
        const col: u32 = switch (ord) {
            .lt => 0,
            .gt => 1,
            .eq => 2,
        };
        if (col != 2) unpaired = true;
        const checking = o.check orelse unpaired;
        for ([2][]const Bytes{ one, two }, [2]u32{ i, j }, 0..) |list, at, f| {
            const consumed = col == 2 or col == f;
            if (!checking or !consumed or disorder[f] or at == 0) continue;
            if (order(o, list[at], list[at - 1]) != .lt) continue;
            disorder[f] = true;
            try sh.write(1, out.items);
            out.clearRetainingCapacity();
            assert(out.items.len == 0);
            try sh.print(2, "comm: file {d} is not in sorted order\n", .{f + 1});
        }
        try commLine(sh, &out, o, col, if (col == 1) two[j] else one[i]);
        counts[col] += 1;
        if (col != 1) i += 1;
        if (col != 0) j += 1;
    }
    if (o.total) try out.print(sh.alloc(), "{d}{s}{d}{s}{d}{s}total\n", .{
        counts[0], o.delim, counts[1], o.delim, counts[2], o.delim,
    });
    try sh.write(1, out.items);
    if (!disorder[0] and !disorder[1]) return 0;
    try sh.write(2, "comm: input is not in sorted order\n");
    return 1;
}

fn commLine(sh: *Shell, out: *std.ArrayList(u8), o: Comm, col: u32, line: Bytes) Error!void {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(col < 3);
    if (!o.show[col]) return;
    for (0..col) |c| if (o.show[c]) try out.appendSlice(sh.alloc(), o.delim);
    try out.appendSlice(sh.alloc(), line);
    try out.append(sh.alloc(), o.end);
}

fn commArgs(sh: *Shell, argv: []const Bytes, o: *Comm) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    var files: std.ArrayList(Bytes) = .empty;
    var done = false;
    for (argv[1..]) |arg| {
        if (done or arg.len < 2 or arg[0] != '-') {
            try files.append(sh.alloc(), arg);
            assert(files.items.len > 0);
        } else if (std.mem.eql(u8, arg, "--")) {
            done = true;
        } else if (std.mem.startsWith(u8, arg, "--output-delimiter=")) {
            o.delim = arg["--output-delimiter=".len..];
        } else if (std.mem.eql(u8, arg, "--total")) {
            o.total = true;
        } else if (std.mem.eql(u8, arg, "--check-order")) {
            o.check = true;
        } else if (std.mem.eql(u8, arg, "--nocheck-order")) {
            o.check = false;
        } else if (std.mem.eql(u8, arg, "--zero-terminated")) {
            o.end = 0;
        } else if (arg[1] == '-') {
            return usage(sh, "comm", "unrecognized option '{s}'", .{arg}, 1);
        } else for (arg[1..]) |c| switch (c) {
            '1', '2', '3' => o.show[c - '1'] = false,
            'z' => o.end = 0,
            'i' => o.fold = true,
            else => return usage(sh, "comm", "invalid option -- '{c}'", .{c}, 1),
        };
    }
    if (files.items.len == 0) return usage(sh, "comm", "missing operand", .{}, 1);
    if (files.items.len == 1)
        return usage(sh, "comm", "missing operand after \u{2018}{s}\u{2019}", .{files.items[0]}, 1);
    if (files.items.len > 2)
        return usage(sh, "comm", "extra operand \u{2018}{s}\u{2019}", .{files.items[2]}, 1);
    o.files = .{ files.items[0], files.items[1] };
    return null;
}

/// A byte as `cat -v` shows it: `^X` for controls and `M-` before high bytes.
fn visible(buf: *[8]u8, c: u8) Bytes {
    var n: u32 = 0;
    var b = c;
    if (b >= 128) {
        @memcpy(buf[0..2], "M-");
        n = 2;
        b -= 128;
    }
    if (b < 32 or b == 127) {
        buf[n] = '^';
        buf[n + 1] = if (b == 127) '?' else b + 64;
        n += 2;
    } else {
        buf[n] = b;
        n += 1;
    }
    assert(n <= 4);
    return buf[0..n];
}

/// Reads a byte count with an optional suffix: `k`, `K`, `M`, `G`, or `kB` for 1000.
fn byteCount(text: Bytes) ?u64 {
    assert(text.len <= max_len);
    var end: u32 = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    assert(end <= text.len);
    if (end == 0) return null;
    const n = std.fmt.parseInt(u64, text[0..end], 10) catch return null;
    const suffix = text[end..];
    const unit: u64 = if (suffix.len == 0) 1 else switch (suffix[0]) {
        'k', 'K' => if (std.mem.eql(u8, suffix[1..], "B")) 1000 else 1024,
        'M' => 1 << 20,
        'G' => 1 << 30,
        else => return null,
    };
    if (suffix.len > 2 or (suffix.len == 2 and suffix[1] != 'B' and suffix[1] != 'i')) return null;
    assert(unit > 0);
    return n *| unit;
}

const Cmp = struct {
    silent: bool = false,
    list: bool = false,
    bytes: bool = false,
    limit: ?u64 = null,
    skip: [2]u64 = .{ 0, 0 },
    files: [2]Bytes = .{ "", "-" },
};

fn cmpArgs(sh: *Shell, argv: []const Bytes, o: *Cmp) ?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    var operands: [4]Bytes = undefined;
    var n: u32 = 0;
    var k: u32 = 1;
    while (k < argv.len) : (k += 1) {
        const arg = argv[k];
        const eq = std.mem.findScalar(u8, arg, '=');
        const name = if (std.mem.startsWith(u8, arg, "--")) arg[0 .. eq orelse arg.len] else arg;
        if (arg.len < 2 or arg[0] != '-') {
            if (n == 4) return usage(sh, "cmp", "extra operand '{s}'", .{arg}, 2);
            operands[n] = arg;
            n += 1;
        } else if (eql(name, "-s") or eql(name, "--quiet") or eql(name, "--silent")) {
            o.silent = true;
        } else if (eql(name, "-l") or eql(name, "--verbose")) {
            o.list = true;
        } else if (eql(name, "-b") or eql(name, "--print-bytes")) {
            o.bytes = true;
        } else if (eql(name, "-lb") or eql(name, "-bl")) {
            o.list = true;
            o.bytes = true;
        } else if (name[1] == 'n' or name[1] == 'i' or eql(name, "--bytes") or
            eql(name, "--ignore-initial"))
        {
            const v = if (eq) |e| arg[e + 1 ..] else if (arg.len > 2 and arg[1] != '-')
                arg[2..]
            else blk: {
                k += 1;
                const missing = "option requires an argument -- '{c}'";
                if (k >= argv.len) return usage(sh, "cmp", missing, .{name[1]}, 2);
                break :blk argv[k];
            };
            if (name[1] == 'n' or eql(name, "--bytes")) {
                o.limit = byteCount(v) orelse
                    return usage(sh, "cmp", "invalid --bytes value '{s}'", .{v}, 2);
            } else if (skips(v)) |pair| {
                o.skip = pair;
            } else return usage(sh, "cmp", "invalid --ignore-initial value '{s}'", .{v}, 2);
        } else return usage(sh, "cmp", "invalid option -- '{s}'", .{arg[1..]}, 2);
    }
    if (n == 0) return usage(sh, "cmp", "missing operand", .{}, 2);
    o.files[0] = operands[0];
    if (n > 1) o.files[1] = operands[1];
    for (2..@max(n, 2)) |m| {
        o.skip[m - 2] = byteCount(operands[m]) orelse
            return usage(sh, "cmp", "invalid --ignore-initial value '{s}'", .{operands[m]}, 2);
    }
    return null;
}

fn eql(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

/// Reads `SKIP` or `SKIP1:SKIP2`.
fn skips(v: Bytes) ?[2]u64 {
    assert(v.len <= max_len);
    const colon = std.mem.findScalar(u8, v, ':');
    const first = byteCount(v[0 .. colon orelse v.len]) orelse return null;
    const second = if (colon) |c| byteCount(v[c + 1 ..]) orelse return null else first;
    if (colon) |c| assert(c < v.len);
    return .{ first, second };
}

/// Compares two files byte by byte. Returns 0 when equal, 1 when they differ, 2 on trouble.
pub fn cmp(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    const a = sh.alloc();
    var o: Cmp = .{};
    if (cmpArgs(sh, argv, &o)) |status| return status;
    var data: [2]Bytes = undefined;
    for (o.files, 0..) |f, k| {
        const read = if (eql(f, "-")) sh.takeInput() else sh.readPath(a, f) catch |e| {
            if (o.silent) return 2;
            _ = builtins.toolError(sh, "cmp", f, e);
            return 2;
        };
        data[k] = read[@min(o.skip[k], read.len)..];
    }
    var n = @min(data[0].len, data[1].len);
    if (o.limit) |l| n = @min(n, l);
    var out: std.ArrayList(u8) = .empty;
    var line: u64 = 1;
    var differ = false;
    const width = std.fmt.count("{d}", .{n});
    for (0..n) |i| {
        const x = data[0][i];
        const y = data[1][i];
        if (x == y) {
            if (x == '\n') line += 1;
            continue;
        }
        differ = true;
        if (o.silent) return 1;
        var b1: [8]u8 = undefined;
        var b2: [8]u8 = undefined;
        if (!o.list) {
            try out.print(a, "{s} {s} differ: byte {d}, line {d}", .{
                o.files[0], o.files[1], i + 1, line,
            });
            if (o.bytes) try out.print(a, " is {o:>3} {s} {o:>3} {s}", .{
                x, visible(&b1, x), y, visible(&b2, y),
            });
            try out.append(a, '\n');
            assert(out.items.len > 0);
            break;
        }
        try out.print(a, "{d:>[1]}", .{ i + 1, width });
        if (o.bytes) {
            try out.print(a, " {o:>3} {s:<4} {o:>3} {s}\n", .{
                x, visible(&b1, x), y, visible(&b2, y),
            });
        } else try out.print(a, " {o:>3} {o:>3}\n", .{ x, y });
    }
    try sh.write(1, out.items);
    const short = data[0].len != data[1].len and (o.limit == null or o.limit.? > n);
    if (!short) return @intFromBool(differ);
    if (differ and !o.list) return 1;
    if (o.silent) return 1;
    const which = if (data[0].len < data[1].len) o.files[0] else o.files[1];
    if (n == 0) {
        try sh.print(2, "cmp: EOF on {s} which is empty\n", .{which});
    } else if (o.list) {
        try sh.print(2, "cmp: EOF on {s} after byte {d}\n", .{ which, n });
    } else {
        const last = line - @intFromBool(data[0][n - 1] == '\n');
        try sh.print(2, "cmp: EOF on {s} after byte {d}, line {d}\n", .{ which, n, last });
    }
    return 1;
}

/// The display flags of `cat`, as GNU coreutils 9.4 reads them.
const CatFlags = struct {
    v: bool = false,
    e: bool = false,
    t: bool = false,
    n: bool = false,
    b: bool = false,
    s: bool = false,
};

const CatState = struct { line: u64 = 0, blanks: u32 = 0, start: bool = true };

/// Applies `cat`'s display flags to one input. `line` and `blank` carry across inputs, as
/// GNU cat numbers and squeezes the concatenation.
fn catShow(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    data: Bytes,
    f: CatFlags,
    state: *CatState,
) Error!void {
    assert(data.len <= max_len);
    for (data) |c| {
        if (state.start) {
            const blank = c == '\n';
            if (blank) state.blanks += 1 else state.blanks = 0;
            if (f.s and blank and state.blanks > 1) continue;
            if (f.n and !(f.b and blank)) {
                state.line += 1;
                try out.print(a, "{d: >6}\t", .{state.line});
            }
            state.start = false;
        }
        if (c == '\n') {
            if (f.e) try out.append(a, '$');
            try out.append(a, '\n');
            assert(out.items.len > 0);
            state.start = true;
            continue;
        }
        if (c == '\t' and !f.t) {
            try out.append(a, c);
            continue;
        }
        if (!f.v and c != '\t') {
            try out.append(a, c);
            continue;
        }
        var b = c;
        if (b >= 128) {
            try out.appendSlice(a, "M-");
            b -= 128;
        }
        if (b < 32) {
            try out.appendSlice(a, &.{ '^', b + 64 });
        } else if (b == 127) {
            try out.appendSlice(a, "^?");
        } else try out.append(a, b);
    }
    assert(out.items.len >= 0);
}

/// Runs `cat`: each operand in order, `-` standard input, with GNU's display flags. Without
/// flags it parks on a full pipeline pipe it writes or an empty one it reads, and goes on
/// from the same operand and offset.
pub fn cat(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    const a = sh.alloc();
    var f: CatFlags = .{};
    var paths: std.ArrayList(Bytes) = .empty;
    var done = false;
    for (argv[1..]) |arg| {
        if (done or arg.len < 2 or arg[0] != '-') {
            try paths.append(a, arg);
            assert(paths.items.len > 0);
        } else if (std.mem.eql(u8, arg, "--")) {
            done = true;
        } else if (arg[1] == '-') {
            const long = [_]struct { n: Bytes, c: u8 }{
                .{ .n = "--show-nonprinting", .c = 'v' }, .{ .n = "--show-ends", .c = 'E' },
                .{ .n = "--show-tabs", .c = 'T' },        .{ .n = "--number", .c = 'n' },
                .{ .n = "--number-nonblank", .c = 'b' },  .{ .n = "--squeeze-blank", .c = 's' },
                .{ .n = "--show-all", .c = 'A' },
            };
            const c = for (long) |l| {
                if (std.mem.eql(u8, l.n, arg)) break l.c;
            } else return usage(sh, "cat", "unrecognized option '{s}'", .{arg}, 1);
            if (!catFlag(&f, c)) unreachable;
        } else for (arg[1..]) |c| {
            if (!catFlag(&f, c)) return usage(sh, "cat", "invalid option -- '{c}'", .{c}, 1);
        }
    }
    if (paths.items.len == 0) try paths.append(a, "-");
    const plain = !(f.v or f.e or f.t or f.n or f.b or f.s);
    const from = sh.unpark(cat) orelse interp.Resume{ .tool = cat, .argv = argv };
    var state: CatState = .{};
    var status = from.status;
    var offset: u32 = @intCast(from.offset);
    // With flags, `cat` shows standard input once its writers end.
    if (!plain and jobs.namesStdin(paths.items) and jobs.readWaits(sh, .end)) {
        sh.parking = .{ .tool = cat, .argv = argv };
        return 0;
    }
    for (paths.items[from.item..], from.item..) |path, item| {
        defer offset = 0;
        const parked = if (!plain) false else if (std.mem.eql(u8, path, "-"))
            try catInput(sh)
        else switch (try catStream(sh, path, &offset)) {
            .parked => true,
            .done => continue,
            .none => false,
        };
        if (parked) {
            sh.parking = .{
                .tool = cat,
                .argv = argv,
                .item = @intCast(item),
                .offset = offset,
                .status = status,
            };
            return 0;
        }
        if (plain and std.mem.eql(u8, path, "-")) continue;
        const data = input(sh, "cat", path) orelse {
            status = 1;
            continue;
        };
        if (plain) {
            try sh.write(1, data);
            continue;
        }
        var out: std.ArrayList(u8) = .empty;
        try catShow(a, &out, data, f, &state);
        try sh.write(1, out.items);
    }
    return status;
}

/// The bytes plain `cat` passes on at once from a volume file.
const cat_chunk = 256 << 10;

/// How `catStream` left a file: copied, parked on a full pipe at the offset, or not a
/// volume file it streams.
const Streamed = enum { done, parked, none };

/// Copies a volume file from `offset` to a captured standard output in borrowed chunks, so
/// no copy of the whole file lands in fresh memory first. Returns `none` when `path` is no
/// volume file or standard output is a file, which a chunk could be read back from.
fn catStream(sh: *Shell, path: Bytes, offset: *u32) Error!Streamed {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(path.len <= std.math.maxInt(u32));
    if (path.len == 0) return .none;
    const open = sh.env.fds[1] orelse return .none;
    if (open != .out or open.out.kind != .capture) return .none;
    const full = sh.volumeFile(sh.alloc(), path) orelse return .none;
    for (0..std.math.maxInt(u32) / cat_chunk + 1) |_| {
        const data = try sh.readRange(full, offset.*, cat_chunk);
        offset.* += @intCast(data.len);
        try sh.write(1, data);
        if (sh.signal == 13 or data.len < cat_chunk) break;
        if (jobs.writeBlocks(sh)) return .parked;
    }
    return .done;
}

/// Copies standard input to standard output as it arrives. Returns true when it parked on
/// an empty pipeline pipe it reads or a full one it writes, and false at the input's end or
/// when the output pipe closed.
fn catInput(sh: *Shell) Error!bool {
    assert(sh.frames.items.len <= interp.max_frames);
    for (0..std.math.maxInt(u32)) |_| {
        const data = sh.takeInput();
        if (data.len > 0) {
            try sh.write(1, data);
            if (sh.signal == 13) return false;
            if (jobs.writeBlocks(sh)) return true;
        }
        if (jobs.readWaits(sh, .some)) return true;
        // An input that holds nothing once it need not wait has ended.
        const in = sh.input() orelse return false;
        if (in.pos >= in.data.len) return false;
    }
    unreachable;
}

fn catFlag(f: *CatFlags, c: u8) bool {
    switch (c) {
        'v' => f.v = true,
        'E' => f.e = true,
        'T' => f.t = true,
        'e' => {
            f.v = true;
            f.e = true;
        },
        't' => {
            f.v = true;
            f.t = true;
        },
        'A' => {
            f.v = true;
            f.e = true;
            f.t = true;
        },
        'n' => f.n = true,
        'b' => {
            f.n = true;
            f.b = true;
        },
        's' => f.s = true,
        'u' => {},
        else => return false,
    }
    return true;
}
