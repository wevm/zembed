//! `wc` as GNU coreutils 9.7 counts ("wc invocation"): lines, words, characters, bytes and the
//! longest line's width, in that order, for each file and a total. The field width follows
//! wc.c's compute_number_width: the digits of the regular files' total size, at least 7 when
//! standard input takes part, and 1 for one count of one input.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const scan = @import("scan.zig");
const jobs = @import("jobs.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
const max_len = std.math.maxInt(u32);

/// The counts of one input, in output order: lines, words, chars, bytes, longest.
const Counts = [5]u64;
/// The option letter of each count, in output order.
const letters = "lwmcL";

const Options = struct {
    shown: [5]bool = @splat(false),
    /// When the total prints: `a`uto, al`w`ays, `o`nly or `n`ever.
    total: u8 = 'a',
    files: std.ArrayList(Bytes) = .empty,
};

fn usage(sh: *Shell, text: Bytes) Error!u8 {
    assert(text.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    try sh.print(2, "wc: {s}\nTry 'wc --help' for more information.\n", .{text});
    return 1;
}

fn long(sh: *Shell, o: *Options, arg: Bytes) Error!?u8 {
    assert(arg.len > 2);
    assert(arg[0] == '-');
    const map = std.StaticStringMap(u8).initComptime(.{
        .{ "--lines", 'l' },        .{ "--words", 'w' },           .{ "--chars", 'm' },
        .{ "--bytes", 'c' },        .{ "--max-line-length", 'L' }, .{ "--total=auto", 'a' },
        .{ "--total=always", 'W' }, .{ "--total=only", 'o' },      .{ "--total=never", 'n' },
    });
    const which = map.get(arg) orelse {
        if (std.mem.startsWith(u8, arg, "--total=")) {
            const text = try sh.alloc().print(
                "invalid argument \u{2018}{s}\u{2019} for \u{2018}--total\u{2019}",
                .{arg["--total=".len..]},
            );
            return try usage(sh, text);
        }
        return try usage(sh, try sh.alloc().print("unrecognized option '{s}'", .{arg}));
    };
    switch (which) {
        'a', 'o', 'n' => o.total = which,
        'W' => o.total = 'w',
        else => o.shown[std.mem.findScalar(u8, letters, which).?] = true,
    }
    return null;
}

fn parse(sh: *Shell, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var done = false;
    for (argv[1..]) |arg| {
        if (done or arg.len < 2 or arg[0] != '-') {
            try o.files.append(sh.alloc(), arg);
        } else if (std.mem.eql(u8, arg, "--")) {
            done = true;
        } else if (arg[1] == '-') {
            if (try long(sh, o, arg)) |status| return status;
        } else for (arg[1..]) |c| {
            const index = std.mem.findScalar(u8, letters, c) orelse
                return try usage(sh, try sh.alloc().print("invalid option -- '{c}'", .{c}));
            o.shown[index] = true;
        }
    }
    if (std.mem.findScalar(bool, &o.shown, true) == null) {
        o.shown[0] = true;
        o.shown[1] = true;
        o.shown[3] = true;
    }
    return null;
}

/// The counts `shown` asks for, each in one vector pass. The longest line's width needs
/// the byte loop of `countAll`.
fn count(data: Bytes, shown: [5]bool) Counts {
    assert(data.len <= max_len);
    if (shown[4]) return countAll(data);
    return .{
        if (shown[0]) scan.count(data, '\n') else 0,
        if (shown[1]) scan.words(data) else 0,
        if (shown[2]) scan.chars(data) else 0,
        data.len,
        0,
    };
}

fn countAll(data: Bytes) Counts {
    var carry: Carry = .{};
    return countFrom(data, &carry);
}

/// What a chunk's counts take from the chunk before: whether it ended inside a word, and
/// its last line's width so far.
const Carry = struct { inside: bool = false, column: u64 = 0 };

/// The counts of `data` after a chunk that left `carry`, which it then updates.
fn countFrom(data: Bytes, carry: *Carry) Counts {
    assert(data.len <= max_len);
    assert(letters.len == 5);
    var counts: Counts = @splat(0);
    var inside = carry.inside;
    var column = carry.column;
    counts[4] = column;
    defer carry.* = .{ .inside = inside, .column = column };
    for (data) |ch| {
        if (ch == '\n') counts[0] += 1;
        const word = !std.ascii.isWhitespace(ch);
        if (word and !inside) counts[1] += 1;
        inside = word;
        if (ch & 0xc0 != 0x80) counts[2] += 1;
        switch (ch) {
            '\r', '\n', 12 => column = 0,
            '\t' => column += 8 - column % 8,
            else => if (std.ascii.isPrint(ch) or ch >= 0xc0) {
                column += 1;
            },
        }
        counts[4] = @max(counts[4], column);
    }
    counts[3] = data.len;
    return counts;
}

/// One input's counts, or null when it could not be read.
const Input = struct { name: ?Bytes, counts: ?Counts, regular: bool };

/// `wc [OPTION]... [FILE]...`. Standard input alone on a pipeline's pipe that a process
/// still writes counts as it arrives, parking on the empty pipe. Otherwise standard input
/// counts once its writers end.
pub fn wc(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{};
    if (try parse(sh, argv, &o)) |status| return status;
    const a = sh.alloc();
    var inputs: std.ArrayList(Input) = .empty;
    var status: u8 = 0;
    const resumed = sh.unpark(wc);
    const reads = o.files.items.len == 0 or jobs.namesStdin(o.files.items);
    if (o.files.items.len == 0 and (resumed != null or !jobs.inputEnded(sh))) {
        const counts = stream(sh, argv, o.shown, resumed) orelse return 0;
        try inputs.append(a, .{ .name = null, .counts = counts, .regular = false });
    } else if (reads and jobs.readWaits(sh, .end)) {
        sh.parking = .{ .tool = wc, .argv = argv };
        return 0;
    } else if (o.files.items.len == 0) {
        const counts = count(sh.takeInput(), o.shown);
        try inputs.append(a, .{ .name = null, .counts = counts, .regular = false });
    }
    for (o.files.items) |path| {
        if (std.mem.eql(u8, path, "-")) {
            const counts = count(sh.takeInput(), o.shown);
            try inputs.append(a, .{ .name = path, .counts = counts, .regular = false });
            continue;
        }
        // The counts take the bytes before the next volume request.
        const data = sh.viewPath(a, path) catch |e| {
            status = builtins.toolError(sh, "wc", path, e);
            try inputs.append(a, .{ .name = path, .counts = null, .regular = false });
            continue;
        };
        try inputs.append(a, .{
            .name = path,
            .counts = count(data, o.shown),
            .regular = true,
        });
    }
    try write(sh, &o, inputs.items);
    assert(inputs.items.len > 0);
    return status;
}

/// Counts standard input from the totals a parked call left, chunk by chunk as a pipeline's
/// pipe fills. Returns null once it parked on the empty pipe.
fn stream(sh: *Shell, argv: []const Bytes, shown: [5]bool, resumed: ?interp.Resume) ?Counts {
    assert(argv.len > 0);
    var r = resumed orelse interp.Resume{ .tool = wc, .argv = argv };
    var carry: Carry = .{ .inside = r.values[5] & 1 != 0, .column = r.values[5] >> 1 };
    for (0..std.math.maxInt(u32)) |_| {
        const data = sh.takeInput();
        const counts = if (shown[4]) countFrom(data, &carry) else counts: {
            var c = count(data, shown);
            // A word that spans two chunks starts once.
            if (shown[1] and carry.inside and data.len > 0 and !std.ascii.isWhitespace(data[0]))
                c[1] -= 1;
            if (data.len > 0) carry.inside = !std.ascii.isWhitespace(data[data.len - 1]);
            break :counts c;
        };
        for (r.values[0..4], counts[0..4]) |*v, c| v.* += c;
        r.values[4] = @max(r.values[4], counts[4]);
        r.values[5] = @intFromBool(carry.inside) | carry.column << 1;
        if (jobs.readWaits(sh, .some)) {
            sh.parking = r;
            return null;
        }
        // A pipe that need not wait and holds nothing has ended.
        const in = sh.input() orelse break;
        if (in.pos >= in.data.len) break;
    }
    return r.values[0..5].*;
}

fn width(o: *const Options, inputs: []const Input) u32 {
    assert(inputs.len > 0);
    assert(o.total != 0);
    const fields = std.mem.countScalar(bool, &o.shown, true);
    if (fields == 1 and inputs.len == 1) return 1;
    // An input that failed to open takes no part, as wc.c skips a failed fstat.
    var minimum: u32 = 1;
    var total: u64 = 0;
    for (inputs) |in| {
        const counts = in.counts orelse continue;
        if (in.regular) total += counts[3] else minimum = 7;
    }
    var digits: u32 = 1;
    while (total >= 10) : (total /= 10) digits += 1;
    return @max(digits, minimum);
}

fn write(sh: *Shell, o: *const Options, inputs: []const Input) Error!void {
    assert(inputs.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    const a = sh.alloc();
    const w = width(o, inputs);
    var out: std.ArrayList(u8) = .empty;
    var sum: Counts = @splat(0);
    for (inputs) |in| {
        const counts = in.counts orelse continue;
        for (&sum, counts, 0..) |*s, c, k| s.* = if (k == 4) @max(s.*, c) else s.* + c;
        if (o.total == 'o') continue;
        try line(a, &out, o, w, counts, in.name);
    }
    const total = switch (o.total) {
        'a' => inputs.len > 1,
        'n' => false,
        else => true,
    };
    if (total) try line(a, &out, o, w, sum, if (o.total == 'o') null else "total");
    try sh.write(1, out.items);
}

fn line(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    o: *const Options,
    w: u32,
    counts: Counts,
    name: ?Bytes,
) Error!void {
    assert(w >= 1);
    assert(w <= 20);
    var first = true;
    for (counts, o.shown) |c, shown| {
        if (!shown) continue;
        if (!first) try out.append(a, ' ');
        try out.print(a, "{d:>[1]}", .{ c, w });
        first = false;
    }
    if (name) |n| try out.print(a, " {s}", .{n});
    try out.append(a, '\n');
}
