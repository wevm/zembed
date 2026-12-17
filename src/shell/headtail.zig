//! `head` and `tail` as GNU coreutils 9.7 print the ends of files ("head invocation" and
//! "tail invocation"): `-n` and `-c` counts with size suffixes, head's negative counts, tail's
//! `+N` starts, the old `-N` and `+N` forms, and `==>` headers for several files. tail also
//! takes BSD's `-r`, which prints its lines in reverse, and `-f`, which waits on the shell's
//! virtual clock after the file's end, since no file grows while it waits.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const timeout = @import("timeout.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
const max_len = std.math.maxInt(u32);

const Options = struct {
    tail: bool,
    bytes: bool = false,
    count: u64 = 10,
    /// head's `-n -N` drops the last N, and tail's `+N` starts at the Nth.
    other_end: bool = false,
    counted: bool = false,
    quiet: bool = false,
    verbose: bool = false,
    reverse: bool = false,
    follow: bool = false,
    end: u8 = '\n',
    files: std.ArrayList(Bytes) = .empty,

    fn name(o: *const Options) Bytes {
        assert(o.count <= std.math.maxInt(u64));
        assert(o.end == 0 or o.end == '\n');
        return if (o.tail) "tail" else "head";
    }
};

fn usage(sh: *Shell, o: *const Options, text: Bytes) Error!u8 {
    assert(text.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    try sh.print(2, "{s}: {s}\nTry '{s} --help' for more information.\n", .{
        o.name(),
        text,
        o.name(),
    });
    return 1;
}

/// The multiplier of a size suffix, as GNU's xstrtoumax reads `bkKmMGTPEZY` with an optional
/// `B` for powers of 1000 or `iB` for powers of 1024.
fn multiplier(suffix: Bytes) ?u64 {
    assert(suffix.len <= max_len);
    assert(suffix.len > 0);
    if (std.mem.eql(u8, suffix, "b")) return 512;
    const power: u6 = switch (suffix[0]) {
        'k', 'K' => 1,
        'm', 'M' => 2,
        'g', 'G' => 3,
        't', 'T' => 4,
        'p', 'P' => 5,
        'e', 'E' => 6,
        else => return null,
    };
    const rest = suffix[1..];
    const base: u64 = if (std.mem.eql(u8, rest, "B")) 1000 else if (rest.len == 0 or
        std.mem.eql(u8, rest, "iB")) 1024 else return null;
    var value: u64 = 1;
    var i: u6 = 0;
    while (i < power) : (i += 1) value *= base;
    return value;
}

/// Reads a count with its sign. Returns false after printing GNU's error.
fn count(sh: *Shell, o: *Options, text: Bytes) Error!bool {
    assert(text.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    var digits = text;
    if (digits.len > 0 and (digits[0] == '+' or digits[0] == '-')) {
        o.other_end = (digits[0] == '+') == o.tail;
        digits = digits[1..];
    } else o.other_end = false;
    const stop = std.mem.findNone(u8, digits, "0123456789") orelse digits.len;
    const scale: ?u64 = if (stop == digits.len) 1 else multiplier(digits[stop..]);
    const value = if (stop == 0) null else std.fmt.parseInt(u64, digits[0..stop], 10) catch
        std.math.maxInt(u64);
    if (scale == null or value == null) {
        const what = if (o.bytes) "bytes" else "lines";
        try sh.print(2, "{s}: invalid number of {s}: \u{2018}{s}\u{2019}\n", .{
            o.name(),
            what,
            text,
        });
        return false;
    }
    o.count = std.math.mul(u64, value.?, scale.?) catch std.math.maxInt(u64);
    o.counted = true;
    return true;
}

/// Reads the old `-N` or tail's `+N` form, which only the first argument takes.
fn old(o: *Options, arg: Bytes) bool {
    assert(o.files.items.len == 0);
    // An empty operand names a file, which `head` then fails to open.
    if (arg.len < 2) return false;
    assert(arg.len >= 2);
    if (arg[0] != '-' and !(o.tail and arg[0] == '+')) return false;
    var digits = arg[1..];
    if (digits[digits.len - 1] == 'c') {
        o.bytes = true;
        digits = digits[0 .. digits.len - 1];
    }
    if (digits.len == 0) return false;
    if (std.mem.findNone(u8, digits, "0123456789") != null) return false;
    o.count = std.fmt.parseInt(u64, digits, 10) catch std.math.maxInt(u64);
    o.other_end = arg[0] == '+';
    o.counted = true;
    return true;
}

/// Applies a long option. Returns a status after a usage error.
fn long(sh: *Shell, o: *Options, arg: Bytes, next: ?Bytes, used: *bool) Error!?u8 {
    assert(arg.len > 2);
    assert(!used.*);
    const name, const inline_value = if (std.mem.findScalar(u8, arg, '=')) |i|
        .{ arg[2..i], @as(?Bytes, arg[i + 1 ..]) }
    else
        .{ arg[2..], @as(?Bytes, null) };
    const map = std.StaticStringMap(u8).initComptime(.{
        .{ "lines", 'n' },          .{ "bytes", 'c' },   .{ "quiet", 'q' },
        .{ "silent", 'q' },         .{ "verbose", 'v' }, .{ "zero-terminated", 'z' },
        .{ "follow", 'f' },         .{ "retry", 'x' },   .{ "pid", 'p' },
        .{ "sleep-interval", 's' },
    });
    const which = map.get(name) orelse
        return try usage(sh, o, try sh.alloc().print("unrecognized option '{s}'", .{arg}));
    switch (which) {
        'q' => o.quiet = true,
        'v' => o.verbose = true,
        'z' => o.end = 0,
        'f' => o.follow = o.tail,
        'x' => {},
        else => {
            const value = inline_value orelse value: {
                used.* = true;
                break :value next orelse return try usage(
                    sh,
                    o,
                    try sh.alloc().print("option '--{s}' requires an argument", .{name}),
                );
            };
            if (which == 'n' or which == 'c') {
                o.bytes = which == 'c';
                if (!try count(sh, o, value)) return 1;
            }
        },
    }
    return null;
}

fn short(sh: *Shell, o: *Options, arg: Bytes, next: ?Bytes, used: *bool) Error!?u8 {
    assert(arg.len > 1);
    assert(!used.*);
    var k: u32 = 1;
    while (k < arg.len) : (k += 1) switch (arg[k]) {
        'q' => o.quiet = true,
        'v' => o.verbose = true,
        'z' => o.end = 0,
        'r' => o.reverse = o.tail,
        'f', 'F' => o.follow = o.tail,
        'n', 'c', 's' => |which| {
            const value = if (k + 1 < arg.len) arg[k + 1 ..] else value: {
                used.* = true;
                break :value next orelse return try usage(sh, o, try sh.alloc().print(
                    "option requires an argument -- '{c}'",
                    .{which},
                ));
            };
            if (which == 's') return null;
            o.bytes = which == 'c';
            if (!try count(sh, o, value)) return 1;
            return null;
        },
        else => |c| return try usage(sh, o, try sh.alloc().print(
            "invalid option -- '{c}'",
            .{c},
        )),
    };
    return null;
}

/// Whether tail's obsolete `-N` or `+N` stands where GNU's parse_obsolete_option takes it:
/// alone, before one operand, or before `--` and at most one operand.
fn obsoleteFits(argv: []const Bytes) bool {
    assert(argv.len >= 2);
    assert(argv[1].len >= 2);
    if (argv.len == 2) return true;
    const next = argv[2];
    if (argv.len == 3 and !(next.len > 1 and next[0] == '-')) return true;
    return argv.len <= 4 and std.mem.eql(u8, next, "--");
}

fn parse(sh: *Shell, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var i: u32 = 1;
    if (argv.len > 1 and old(o, argv[1])) i = 2;
    if (i == 2 and o.tail and !obsoleteFits(argv)) {
        // GNU tail reads `-N` as a digit option past the obsolete form's argument count.
        const digit = argv[1][1];
        try sh.print(2, "tail: option used in invalid context -- {c}\n", .{digit});
        return 1;
    }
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
        } else if (try short(sh, o, arg, next, &used)) |status| return status;
        if (used) i += 1;
    }
    return null;
}

/// `head [OPTION]... [FILE]...`.
pub fn head(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{ .tail = false };
    return run(sh, &o, argv);
}

/// `tail [OPTION]... [FILE]...`.
pub fn tail(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{ .tail = true };
    return run(sh, &o, argv);
}

fn run(sh: *Shell, o: *Options, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    if (try parse(sh, argv, o)) |status| return status;
    const a = sh.alloc();
    if (o.files.items.len == 0) try o.files.append(a, "-");
    const headers = o.verbose or (o.files.items.len > 1 and !o.quiet);
    var status: u8 = 0;
    var shown: u32 = 0;
    var follow = false;
    for (o.files.items) |path| {
        const stdin = std.mem.eql(u8, path, "-");
        // GNU head reads no more bytes of a pipe than `-c N` prints.
        const exact = !o.tail and o.bytes and !o.other_end;
        const taken: Bytes = blk: {
            if (!stdin) break :blk "";
            break :blk if (exact) sh.takeSome(o.count) else sh.takeInput();
        };
        const data = if (stdin) taken else sh.readPath(a, path) catch |e| {
            status = 1;
            const name = o.name();
            // An empty name opens nothing, where the volume resolves it to the directory.
            if (e == error.IsDirectory and path.len > 0) {
                try sh.print(2, "{s}: error reading '{s}': Is a directory\n", .{ name, path });
                continue;
            }
            const text = if (e == error.NotFound or path.len == 0)
                "No such file or directory"
            else
                "Input/output error";
            try sh.print(2, "{s}: cannot open '{s}' for reading: {s}\n", .{ name, path, text });
            continue;
        };
        follow = follow or !stdin;
        var out: std.ArrayList(u8) = .empty;
        if (headers) {
            if (shown > 0) try out.append(a, '\n');
            try out.print(a, "==> {s} <==\n", .{if (stdin) "standard input" else path});
        }
        shown += 1;
        const part = try slice(sh, o, data);
        try out.appendSlice(a, part);
        if (stdin and !o.tail and !o.other_end and !o.bytes) sh.giveBack(unread(sh, data, part));
        try sh.write(1, out.items);
    }
    if (o.follow and follow) return timeout.sleep(sh, &.{ "sleep", "inf" });
    assert(shown <= o.files.items.len);
    return status;
}

/// The bytes of standard input after what head printed that it leaves unread: none of a
/// pipe's last 8 KiB read, as GNU head reads a pipe in blocks, and the rest of a file,
/// which GNU head seeks back to.
fn unread(sh: *Shell, data: Bytes, part: Bytes) u32 {
    assert(part.len <= data.len);
    assert(data.len <= max_len);
    const in = sh.input() orelse return 0;
    const used: u32 = @intCast(part.len);
    if (!in.pipe) return @intCast(data.len - used);
    const block: u32 = 8192;
    const read = @min(data.len, (used + block - 1) / block * block);
    return @intCast(data.len - read);
}

/// The offset after the first `n` records.
fn forward(data: Bytes, n: u64, end: u8) u32 {
    assert(data.len <= max_len);
    assert(end == 0 or end == '\n');
    var pos: u32 = 0;
    var k: u64 = 0;
    while (k < n and pos < data.len) : (k += 1) {
        const at = std.mem.findScalarPos(u8, data, pos, end) orelse data.len;
        pos = @intCast(@min(at + 1, data.len));
    }
    return pos;
}

/// The offset of the last `n` records. The last byte belongs to the last record, even when
/// it ends one.
fn backward(data: Bytes, n: u64, end: u8) u32 {
    assert(data.len <= max_len);
    assert(end == 0 or end == '\n');
    var at: u32 = @intCast(data.len);
    var k: u64 = 0;
    while (k < n and at > 0) : (k += 1) {
        const prev = std.mem.findScalarLast(u8, data[0 .. at - 1], end) orelse return 0;
        at = @intCast(prev + 1);
    }
    return at;
}

/// The part of one input the options select, its lines reversed for tail's `-r`.
fn slice(sh: *Shell, o: *const Options, data: Bytes) Error!Bytes {
    assert(data.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    const len: u64 = data.len;
    const n = o.count;
    if (o.bytes and !o.reverse) {
        if (!o.tail) return data[0..@intCast(if (o.other_end) len -| n else @min(len, n))];
        return data[@intCast(if (o.other_end) @min(len, n -| 1) else len -| n)..];
    }
    const part = if (!o.tail) data[0..if (o.other_end) backward(data, n, o.end) else forward(
        data,
        n,
        o.end,
    )] else if (o.reverse and !o.counted) data else data[if (o.other_end)
        forward(data, n -| 1, o.end)
    else
        backward(data, n, o.end)..];
    if (!o.reverse) return part;
    const a = sh.alloc();
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, part.len + 1);
    var stop: u32 = @intCast(part.len);
    if (stop > 0 and part[stop - 1] == o.end) stop -= 1;
    var steps: u64 = 0;
    while (steps <= part.len) : (steps += 1) {
        const start: u32 = if (stop == 0) 0 else if (std.mem.findScalarLast(
            u8,
            part[0..stop],
            o.end,
        )) |i| @intCast(i + 1) else 0;
        if (part.len > 0) {
            out.appendSliceAssumeCapacity(part[start..stop]);
            out.appendAssumeCapacity(o.end);
        }
        if (start == 0) break;
        stop = start - 1;
    }
    assert(out.items.len <= part.len + 1);
    return out.items;
}
