//! `head` and `tail` as GNU coreutils 9.7 print the ends of files ("head invocation" and
//! "tail invocation"): `-n` and `-c` counts with size suffixes, head's negative counts, tail's
//! `+N` starts, the old `-N` and `+N` forms, and `==>` headers for several files. tail's `-f`
//! waits on the shell's virtual clock after the file's end, since no file grows while it
//! waits. GNU tail has no BSD `-r` and rejects it, as the GNU goldens record.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const scan = @import("scan.zig");
const builtins = @import("builtins.zig");
const timeout = @import("timeout.zig");
const jobs = @import("jobs.zig");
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
    quiet: bool = false,
    verbose: bool = false,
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

/// `head [OPTION]... [FILE]...`. The first N lines or bytes of standard input alone, on a
/// pipeline's pipe that a process still writes, pass on as they arrive. Otherwise standard
/// input reads once its writers end.
pub fn head(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{ .tail = false };
    const resumed = sh.unpark(head);
    if (try parse(sh, argv, &o)) |status| return status;
    const files = o.files.items;
    const alone = files.len == 0 or (files.len == 1 and std.mem.eql(u8, files[0], "-"));
    const ahead = !o.other_end and o.count > 0 and !o.verbose;
    if (alone and ahead and (resumed != null or !jobs.inputEnded(sh))) {
        return stream(sh, &o, argv, resumed);
    }
    if ((files.len == 0 or jobs.namesStdin(files)) and jobs.readWaits(sh, .end)) {
        sh.parking = .{ .tool = head, .argv = argv };
        return 0;
    }
    return runParsed(sh, &o);
}

/// Passes on the first lines or bytes of standard input as a pipeline's pipe fills, from
/// what a parked call left: `values[0]` still to pass and `values[1]` bytes read before.
fn stream(sh: *Shell, o: *const Options, argv: []const Bytes, resumed: ?interp.Resume) Error!u8 {
    assert(!o.tail);
    assert(o.count > 0);
    var r = resumed orelse interp.Resume{ .tool = head, .argv = argv, .values = .{
        o.count, 0, 0, 0, 0, 0,
    } };
    for (0..std.math.maxInt(u32)) |_| {
        const need = r.values[0];
        const data = if (o.bytes) sh.takeSome(need) else sh.takeInput();
        const end: u32 = if (o.bytes) @intCast(data.len) else forward(data, need, o.end);
        try sh.write(1, data[0..end]);
        const passed = if (o.bytes) end else scan.count(data[0..end], o.end);
        if (passed >= need) {
            // As GNU head reads a pipe in blocks, the next reader starts at a block's end.
            const before = r.values[1];
            const read = @min(before + data.len, std.mem.alignForward(u64, before + end, 8192));
            if (!o.bytes) sh.giveBack(@intCast(before + data.len - read));
            return 0;
        }
        r.values[0] = need - passed;
        r.values[1] += data.len;
        if (jobs.writeBlocks(sh) or jobs.readWaits(sh, .some)) {
            sh.parking = r;
            return 0;
        }
        const in = sh.input() orelse break;
        if (in.pos >= in.data.len) break;
    }
    return 0;
}

/// `tail [OPTION]... [FILE]...`. Standard input alone, on a pipeline's pipe that a process
/// still writes, streams: `+N` passes on what follows its start as it arrives, and the last
/// N lines or bytes stay unread in the pipe, which holds only that window, until its writers
/// end. Otherwise standard input reads once its writers end.
pub fn tail(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{ .tail = true };
    const resumed = sh.unpark(tail);
    if (try parse(sh, argv, &o)) |status| return status;
    const files = o.files.items;
    const alone = files.len == 0 or (files.len == 1 and std.mem.eql(u8, files[0], "-"));
    if (alone and !o.verbose and (resumed != null or !jobs.inputEnded(sh))) {
        if (o.other_end) return from(sh, &o, argv, resumed);
        return window(sh, &o, argv, resumed);
    }
    if ((files.len == 0 or jobs.namesStdin(files)) and jobs.readWaits(sh, .end)) {
        sh.parking = .{ .tool = tail, .argv = argv };
        return 0;
    }
    return runParsed(sh, &o);
}

/// Leaves the last lines or bytes of standard input unread in the pipe and parks until the
/// pipe holds more, then prints them once its writers end, or once a forced read takes the
/// window. It prints in blocks of `park_bytes` and parks on a full pipe with the rest unread,
/// which a parked call marks with `values[0]` = 1 and prints whole.
fn window(sh: *Shell, o: *const Options, argv: []const Bytes, resumed: ?interp.Resume) Error!u8 {
    assert(o.tail);
    assert(!o.other_end);
    const printing = if (resumed) |r| r.values[0] == 1 else false;
    const ended = printing or jobs.inputEnded(sh);
    const data = sh.takeInput();
    const part = if (printing) data else slice(o, data);
    if (!ended) {
        const held: u32 = @intCast(part.len);
        sh.giveBack(held);
        if (jobs.readWaitsPast(sh, held)) {
            sh.parking = .{ .tool = tail, .argv = argv };
            return 0;
        }
        _ = sh.takeInput();
    }
    var rest = part;
    for (0..std.math.maxInt(u32)) |_| {
        const block = rest[0..@min(rest.len, jobs.park_bytes)];
        try sh.write(1, block);
        rest = rest[block.len..];
        if (rest.len == 0) break;
        if (jobs.writeBlocks(sh)) {
            sh.giveBack(@intCast(rest.len));
            sh.parking = .{ .tool = tail, .argv = argv, .values = .{ 1, 0, 0, 0, 0, 0 } };
            return 0;
        }
    }
    assert(rest.len == 0);
    return 0;
}

/// Passes on standard input from tail's `+N` start as a pipeline's pipe fills, from what a
/// parked call left: `values[0]` lines or bytes still to skip.
fn from(sh: *Shell, o: *const Options, argv: []const Bytes, resumed: ?interp.Resume) Error!u8 {
    assert(o.tail);
    assert(o.other_end);
    var r = resumed orelse interp.Resume{ .tool = tail, .argv = argv, .values = .{
        o.count -| 1, 0, 0, 0, 0, 0,
    } };
    for (0..std.math.maxInt(u32)) |_| {
        const skip = r.values[0];
        const data = sh.takeInput();
        const start: u32 = if (o.bytes)
            @intCast(@min(data.len, skip))
        else
            forward(data, skip, o.end);
        r.values[0] = skip - if (o.bytes) start else scan.count(data[0..start], o.end);
        try sh.write(1, data[start..]);
        if (jobs.writeBlocks(sh) or jobs.readWaits(sh, .some)) {
            sh.parking = r;
            return 0;
        }
        const in = sh.input() orelse break;
        if (in.pos >= in.data.len) break;
    }
    return 0;
}

fn runParsed(sh: *Shell, o: *Options) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(o.end == '\n' or o.end == 0);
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
        const ranged = if (stdin or o.other_end) null else try ends(sh, o, path);
        const opened: Error!Bytes = if (stdin) taken else ranged orelse sh.readPath(a, path);
        const data = opened catch |e| {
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
        if (headers) {
            const gap: Bytes = if (shown > 0) "\n" else "";
            const name = if (stdin) "standard input" else path;
            try sh.print(1, "{s}==> {s} <==\n", .{ gap, name });
        }
        shown += 1;
        const part = if (ranged != null) data else slice(o, data);
        if (stdin and !o.tail and !o.other_end and !o.bytes) sh.giveBack(unread(sh, data, part));
        try sh.write(1, part);
    }
    if (o.follow and follow) return timeout.sleep(sh, &.{ "sleep", "inf" });
    assert(shown <= o.files.items.len);
    return status;
}

/// The bytes a ranged read of a volume file asks for at once.
const chunk_bytes = 128 << 10;

/// The part of the volume file `path` that head's first records or bytes or tail's last ones
/// select, read in chunks from the end it prints instead of whole. Null when `path` is no
/// volume file, which `readPath` then reads or reports. The bytes are the shell's, since a
/// borrowed chunk lasts only until the next volume request, which the write can make.
fn ends(sh: *Shell, o: *const Options, path: Bytes) Error!?Bytes {
    assert(!o.other_end);
    assert(o.end == '\n' or o.end == 0);
    const a = sh.alloc();
    const full = sh.volumeFile(a, path) orelse return null;
    if (!o.tail) return try first(sh, o, full);
    const size: u32 = @intCast((sh.stat(a, full) orelse return null).count);
    if (o.bytes) {
        const begin: u32 = @intCast(size -| o.count);
        if (begin == size) return "";
        return try a.dupe(u8, try sh.readRange(full, begin, size - begin));
    }
    // A window that grows from the end until it holds the last records, or the whole file.
    var span: u32 = chunk_bytes;
    for (0..33) |_| {
        const begin = size -| span;
        if (begin == size) return "";
        const data = try sh.readRange(full, begin, size - begin);
        assert(data.len == size - begin);
        const cut = backward(data, o.count, o.end);
        if (begin == 0 or cut > 0) return try a.dupe(u8, data[cut..]);
        span = std.math.mul(u32, span, 2) catch size;
    }
    unreachable;
}

/// head's first records or bytes of the volume file `full`, read in chunks begin its start.
fn first(sh: *Shell, o: *const Options, full: Bytes) Error!Bytes {
    assert(!o.tail);
    assert(full.len > 0);
    var out: std.ArrayList(u8) = .empty;
    var left = o.count;
    var offset: u32 = 0;
    for (0..max_len / chunk_bytes + 1) |_| {
        if (left == 0) break;
        const data = try sh.readRange(full, offset, chunk_bytes);
        offset += @intCast(data.len);
        const records: u64 = if (o.bytes) data.len else scan.count(data, o.end);
        if (records >= left) {
            const cut: u32 = if (o.bytes) @intCast(left) else scan.nth(data, o.end, left);
            try out.appendSlice(sh.alloc(), data[0..cut]);
            break;
        }
        try out.appendSlice(sh.alloc(), data);
        left -= records;
        if (data.len < chunk_bytes) break;
    }
    assert(out.items.len <= max_len);
    return out.items;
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
    return scan.nth(data, end, n);
}

/// The offset of the last `n` records. The last byte belongs to the last record, even when
/// it ends one.
fn backward(data: Bytes, n: u64, end: u8) u32 {
    assert(data.len <= max_len);
    assert(end == 0 or end == '\n');
    if (n == 0 or data.len == 0) return @intCast(data.len);
    return scan.nthLast(data[0 .. data.len - 1], end, n);
}

/// The part of one input the options select.
fn slice(o: *const Options, data: Bytes) Bytes {
    assert(data.len <= max_len);
    assert(o.end == '\n' or o.end == 0);
    const len: u64 = data.len;
    const n = o.count;
    if (o.bytes) {
        if (!o.tail) return data[0..@intCast(if (o.other_end) len -| n else @min(len, n))];
        return data[@intCast(if (o.other_end) @min(len, n -| 1) else len -| n)..];
    }
    if (!o.tail) return data[0..if (o.other_end)
        backward(data, n, o.end)
    else
        forward(data, n, o.end)];
    return data[if (o.other_end) forward(data, n -| 1, o.end) else backward(data, n, o.end)..];
}
