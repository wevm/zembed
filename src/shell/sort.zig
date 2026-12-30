//! The `sort` command, as GNU coreutils 9.4 sorts in the C locale: keys with field and
//! character offsets, the orderings -n, -g, -h, -M, -V, -d, -f, -i and -R, a stable or
//! last-resort byte comparison, -u, -c and -C, -m, -o, -t and -z (coreutils src/sort.c).
//! A key's own ordering options replace the global ones, as `keycompare` applies them.
//! Version order is `filevercmp` from gnulib (lib/filevercmp.c).
const std = @import("std");
const assert = std.debug.assert;
/// The longest slice a command holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const scan = @import("scan.zig");
const Shell = interp.Shell;
const Error = interp.Error;

const Order = struct {
    numeric: bool = false,
    general: bool = false,
    human: bool = false,
    month: bool = false,
    version: bool = false,
    random: bool = false,
    dictionary: bool = false,
    fold: bool = false,
    printable: bool = false,
    reverse: bool = false,
    blanks: bool = false,

    fn any(o: Order) bool {
        return o.numeric or o.general or o.human or o.month or o.version or o.random or
            o.dictionary or o.fold or o.printable or o.reverse or o.blanks;
    }

    /// Applies one option letter. Returns false for a letter that is not an ordering.
    fn set(o: *Order, c: u8) bool {
        switch (c) {
            'n' => o.numeric = true,
            'g' => o.general = true,
            'h' => o.human = true,
            'M' => o.month = true,
            'V' => o.version = true,
            'R' => o.random = true,
            'd' => o.dictionary = true,
            'f' => o.fold = true,
            'i' => o.printable = true,
            'r' => o.reverse = true,
            'b' => o.blanks = true,
            else => return false,
        }
        return true;
    }
};

const Key = struct {
    sfield: u32,
    schar: u32 = 0,
    efield: u32 = 0,
    echar: u32 = 0,
    order: Order = .{},
    eblanks: bool = false,
};

const Options = struct {
    global: Order = .{},
    keys: std.ArrayList(Key) = .empty,
    sep: ?u8 = null,
    unique: bool = false,
    stable: bool = false,
    check: u8 = 0,
    zero: bool = false,
    output: ?Bytes = null,
    files: std.ArrayList(Bytes) = .empty,
};

fn usage(sh: *Shell, comptime fmt: []const u8, args: anytype) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const a = sh.alloc();
    const text = a.print(
        "sort: " ++ fmt ++ "\nTry 'sort --help' for more information.\n",
        args,
    ) catch
        return 2;
    sh.write(2, text) catch {};
    return 2;
}

/// Parses `F[.C][OPTS][,F[.C][OPTS]]`. Returns null for a bad spec.
fn parseKey(spec: Bytes) ?Key {
    assert(spec.len <= max_len);
    var k: Key = .{ .sfield = 0 };
    var i: u32 = 0;
    const num = struct {
        fn f(s: Bytes, pos: *u32) ?u32 {
            assert(s.len <= max_len);
            const start = pos.*;
            assert(start <= s.len);
            while (pos.* < s.len and std.ascii.isDigit(s[pos.*])) pos.* += 1;
            if (pos.* == start) return null;
            return std.fmt.parseInt(u32, s[start..pos.*], 10) catch null;
        }
    }.f;
    k.sfield = num(spec, &i) orelse return null;
    assert(i > 0);
    if (k.sfield == 0) return null;
    if (i < spec.len and spec[i] == '.') {
        i += 1;
        k.schar = num(spec, &i) orelse return null;
    }
    while (i < spec.len and spec[i] != ',') : (i += 1) if (!k.order.set(spec[i])) return null;
    if (i < spec.len) {
        i += 1;
        k.efield = num(spec, &i) orelse return null;
        if (i < spec.len and spec[i] == '.') {
            i += 1;
            k.echar = num(spec, &i) orelse return null;
        }
        while (i < spec.len) : (i += 1) {
            if (spec[i] == 'b') k.eblanks = true;
            if (!k.order.set(spec[i])) return null;
        }
    }
    return k;
}

fn blank(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// Returns the offset where field `f` (1-based) starts.
fn fieldStart(line: Bytes, f: u32, sep: ?u8) u32 {
    assert(f > 0);
    assert(line.len <= max_len);
    var i: u32 = 0;
    var n: u32 = 1;
    while (n < f and i < line.len) : (n += 1) {
        if (sep) |s| {
            const k: u32 = @intCast(std.mem.findScalarPos(u8, line, i, s) orelse line.len);
            if (k == line.len) return k;
            assert(k != line.len);
            i = k + 1;
        } else {
            while (i < line.len and blank(line[i])) i += 1;
            while (i < line.len and !blank(line[i])) i += 1;
        }
    }
    return i;
}

fn fieldEnd(line: Bytes, start: u32, sep: ?u8) u32 {
    assert(start <= line.len);
    assert(line.len <= max_len);
    if (sep) |s| return @intCast(std.mem.findScalarPos(u8, line, start, s) orelse line.len);
    var i = start;
    while (i < line.len and blank(line[i])) i += 1;
    while (i < line.len and !blank(line[i])) i += 1;
    return i;
}

/// Returns the bytes a key covers in a line.
fn keyText(line: Bytes, k: Key, sep: ?u8) Bytes {
    assert(k.sfield > 0);
    assert(line.len <= max_len);
    var s = fieldStart(line, k.sfield, sep);
    if (k.order.blanks) while (s < line.len and blank(line[s])) {
        s += 1;
    };
    if (k.schar > 1) s = @min(line.len, s + k.schar - 1);
    var e = line.len;
    if (k.efield > 0) {
        const fs = fieldStart(line, k.efield, sep);
        if (k.echar == 0) e = fieldEnd(line, fs, sep) else {
            var b = fs;
            if (k.eblanks) while (b < line.len and blank(line[b])) {
                b += 1;
            };
            e = @min(line.len, b + k.echar);
        }
    }
    return line[@min(s, e)..e];
}

fn order3(x: anytype, y: @TypeOf(x)) i32 {
    if (x < y) return -1;
    assert(x >= y);
    if (x > y) return 1;
    assert(x <= y);
    return 0;
}

/// Orders two numbers of `-g`. As in GNU sort, a NaN is below every number, and a NaN with a
/// sign is below one without.
fn orderGeneral(x: f64, y: f64) i32 {
    const known = order3(@intFromBool(!std.math.isNan(x)), @intFromBool(!std.math.isNan(y)));
    if (known != 0) return known;
    if (!std.math.isNan(x)) return order3(x, y);
    assert(std.math.isNan(y));
    return order3(@intFromBool(!std.math.signbit(x)), @intFromBool(!std.math.signbit(y)));
}

/// Parses the number at the start of a key, after blanks, as `-n` reads it.
fn numeric(s: Bytes) f64 {
    assert(s.len <= max_len);
    var i: u32 = 0;
    while (i < s.len and blank(s[i])) i += 1;
    const start = i;
    assert(start <= s.len);
    if (i < s.len and s[i] == '-') i += 1;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
    return std.fmt.parseFloat(f64, s[start..i]) catch 0;
}

fn general(s: Bytes) ?f64 {
    assert(s.len <= max_len);
    const t = std.mem.trim(u8, s, " \t");
    var end = t.len;
    assert(end <= s.len);
    for (0..t.len + 1) |_| {
        if (end == 0) return null;
        if (std.fmt.parseFloat(f64, t[0..end])) |v| return v else |_| end -= 1;
    }
    return null;
}

fn human(s: Bytes) struct { suffix: i32, value: f64 } {
    assert(s.len <= max_len);
    var i: u32 = 0;
    while (i < s.len and blank(s[i])) i += 1;
    const start = i;
    assert(start <= s.len);
    if (i < s.len and s[i] == '-') i += 1;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
    const v = std.fmt.parseFloat(f64, s[start..i]) catch 0;
    assert(i >= start);
    const units = "KMGTPEZYRQ";
    const suffix: i32 = if (i < s.len) blk: {
        const c = std.ascii.toUpper(s[i]);
        const k = std.mem.findScalar(u8, units, c) orelse break :blk 0;
        break :blk @intCast(k + 1);
    } else 0;
    return .{ .suffix = if (v < 0) -suffix else suffix, .value = v };
}

fn month(s: Bytes) u32 {
    assert(s.len <= max_len);
    const t = std.mem.trimStart(u8, s, " \t");
    if (t.len < 3) return 0;
    const names = "JANFEBMARAPRMAYJUNJULAUGSEPOCTNOVDEC";
    assert(names.len == 36);
    for (0..12) |k| {
        if (std.ascii.eqlIgnoreCase(t[0..3], names[k * 3 ..][0..3])) return @intCast(k + 1);
    }
    return 0;
}

fn verOrder(c: ?u8) i32 {
    const x = c orelse return 0;
    if (std.ascii.isDigit(x)) return 0;
    if (std.ascii.isAlphabetic(x)) return x;
    if (x == '~') return -1;
    return @as(i32, x) + 256;
}

/// Debian's version comparison, which `filevercmp` runs on names without their suffixes.
fn verrevcmp(a: Bytes, b: Bytes) i32 {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    var i: u32 = 0;
    var j: u32 = 0;
    const at = struct {
        fn f(s: Bytes, k: u32) ?u8 {
            assert(s.len <= max_len);
            return if (k < s.len) s[k] else null;
        }
    }.f;
    for (0..a.len + b.len + 1) |_| {
        if (i >= a.len and j >= b.len) return 0;
        while ((i < a.len and !std.ascii.isDigit(
            a[i],
        )) or (j < b.len and !std.ascii.isDigit(b[j]))) {
            const ac = verOrder(at(a, i));
            const bc = verOrder(at(b, j));
            if (ac != bc) return ac - bc;
            assert(ac == bc);
            assert(ac == bc);
            i += 1;
            j += 1;
        }
        while (i < a.len and a[i] == '0') i += 1;
        while (j < b.len and b[j] == '0') j += 1;
        var first: i32 = 0;
        while (i < a.len and j < b.len and std.ascii.isDigit(a[i]) and std.ascii.isDigit(b[j])) {
            if (first == 0) first = @as(i32, a[i]) - b[j];
            i += 1;
            j += 1;
        }
        if (i < a.len and std.ascii.isDigit(a[i])) return 1;
        if (j < b.len and std.ascii.isDigit(b[j])) return -1;
        if (first != 0) return first;
    }
    return 0;
}

/// Returns where a name's suffix, `(\.[A-Za-z~][A-Za-z0-9~]*)*$`, starts.
fn suffixStart(s: Bytes) u32 {
    assert(s.len <= max_len);
    var pos: u32 = @intCast(s.len);
    var in_suffix = false;
    for (s, 0..) |c, i| {
        const next_ok = i + 1 < s.len and (std.ascii.isAlphabetic(s[i + 1]) or s[i + 1] == '~');
        if (c == '.' and next_ok) {
            if (!in_suffix) pos = @intCast(i);
            in_suffix = true;
        } else if (!(in_suffix and (std.ascii.isAlphanumeric(c) or c == '~'))) {
            in_suffix = false;
            pos = @intCast(s.len);
        }
    }
    assert(pos <= s.len);
    return pos;
}

fn filevercmp(a: Bytes, b: Bytes) i32 {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    if (std.mem.eql(u8, a, b)) return 0;
    const pa = a[0..suffixStart(a)];
    const pb = b[0..suffixStart(b)];
    assert(pa.len <= a.len);
    assert(pb.len <= b.len);
    const r = if (std.mem.eql(u8, pa, pb)) verrevcmp(a, b) else verrevcmp(pa, pb);
    if (r != 0) return r;
    return switch (std.mem.order(u8, a, b)) {
        .lt => -1,
        .gt => 1,
        .eq => 0,
    };
}

/// Drops the bytes `-d` and `-i` ignore and folds case for `-f`.
fn filtered(a: Allocator, s: Bytes, o: Order) Allocator.Error!Bytes {
    assert(s.len <= max_len);
    if (!o.dictionary and !o.printable and !o.fold) return s;
    var out: std.ArrayList(u8) = .empty;
    assert(out.items.len == 0);
    for (s) |c| {
        if (o.dictionary and !(std.ascii.isAlphanumeric(c) or blank(c))) continue;
        if (o.printable and !std.ascii.isPrint(c)) continue;
        try out.append(a, if (o.fold) std.ascii.toUpper(c) else c);
    }
    return out.items;
}

fn compareKey(a: Allocator, x: Bytes, y: Bytes, o: Order) Allocator.Error!i32 {
    assert(x.len <= max_len);
    assert(y.len <= max_len);
    const r: i32 = blk: {
        if (o.numeric) break :blk order3(numeric(x), numeric(y));
        if (o.general) {
            const gx = general(x);
            const gy = general(y);
            if (gx == null or gy == null) break :blk order3(
                @intFromBool(gx != null),
                @intFromBool(gy != null),
            );
            break :blk orderGeneral(gx.?, gy.?);
        }
        if (o.human) {
            const hx = human(x);
            const hy = human(y);
            if (hx.suffix != hy.suffix) break :blk order3(hx.suffix, hy.suffix);
            break :blk order3(hx.value, hy.value);
        }
        if (o.month) break :blk order3(month(x), month(y));
        if (o.version) break :blk filevercmp(x, y);
        const fx = try filtered(a, x, o);
        assert(fx.len <= x.len);
        const fy = try filtered(a, y, o);
        assert(fy.len <= y.len);
        break :blk switch (std.mem.order(u8, fx, fy)) {
            .lt => -1,
            .gt => 1,
            .eq => 0,
        };
    };
    return if (o.reverse) -r else r;
}

const Ctx = struct {
    a: Allocator,
    o: *const Options,
    failed: bool = false,

    /// Compares two lines by every key, then, unless `-s` or `-u`, by all their bytes.
    fn compare(c: *Ctx, x: Bytes, y: Bytes) i32 {
        assert(x.len <= max_len);
        assert(y.len <= max_len);
        const o = c.o;
        for (o.keys.items) |k0| {
            var k = k0;
            if (!k.order.any()) k.order = o.global;
            assert(k.sfield > 0);
            const r = compareKey(c.a, keyText(x, k, o.sep), keyText(y, k, o.sep), k.order) catch {
                c.failed = true;
                return 0;
            };
            if (r != 0) return r;
        }
        if (o.keys.items.len == 0) {
            const r = compareKey(c.a, x, y, o.global) catch {
                c.failed = true;
                return 0;
            };
            if (r != 0) return r;
        }
        if (o.stable or o.unique) return 0;
        const r: i32 = switch (std.mem.order(u8, x, y)) {
            .lt => -1,
            .gt => 1,
            .eq => 0,
        };
        return if (o.global.reverse) -r else r;
    }

    fn less(c: *Ctx, x: Bytes, y: Bytes) bool {
        assert(x.len <= max_len);
        assert(y.len <= max_len);
        return c.compare(x, y) < 0;
    }
};

fn longOption(sh: *Shell, o: *Options, arg: Bytes) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(arg.len >= 2);
    const eq = std.mem.findScalar(u8, arg, '=');
    const name = arg[2 .. eq orelse arg.len];
    assert(name.len <= arg.len);
    const v = if (eq) |e| arg[e + 1 ..] else "";
    const eql = std.mem.eql;
    if (eql(u8, name, "sort")) {
        const map = [_]struct { n: Bytes, c: u8 }{
            .{ .n = "numeric", .c = 'n' },       .{ .n = "general-numeric", .c = 'g' },
            .{ .n = "human-numeric", .c = 'h' }, .{ .n = "month", .c = 'M' },
            .{ .n = "version", .c = 'V' },       .{ .n = "random", .c = 'R' },
        };
        for (map) |m| if (eql(u8, v, m.n)) {
            _ = o.global.set(m.c);
        };
    } else if (eql(
        u8,
        name,
        "reverse",
    )) o.global.reverse = true else if (eql(u8, name, "unique")) {
        o.unique = true;
    } else if (eql(
        u8,
        name,
        "numeric-sort",
    )) o.global.numeric = true else if (eql(u8, name, "stable")) {
        o.stable = true;
    } else if (eql(u8, name, "version-sort")) o.global.version = true else if (eql(
        u8,
        name,
        "zero-terminated",
    )) {
        o.zero = true;
    } else if (eql(u8, name, "output")) {
        o.output = v;
    } else if (eql(u8, name, "check")) {
        o.check = if (eql(u8, v, "quiet") or eql(u8, v, "silent")) 'C' else 'c';
    } else if (!(eql(u8, name, "parallel") or eql(
        u8,
        name,
        "buffer-size",
    ) or eql(u8, name, "merge"))) {
        return usage(sh, "unrecognized option '{s}'", .{arg});
    }
    return null;
}

fn option(sh: *Shell, a: Allocator, o: *Options, argv: []const Bytes, i: *u32) Error!?u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(sh.timeout_count <= interp.max_timeouts);
    const arg = argv[i.*];
    assert(arg.len >= 2);
    assert(arg[0] == '-');
    if (std.mem.startsWith(u8, arg, "--")) return longOption(sh, o, arg);
    var k: u32 = 1;
    while (k < arg.len) : (k += 1) {
        const c = arg[k];
        if (o.global.set(c)) continue;
        switch (c) {
            'u' => o.unique = true,
            's' => o.stable = true,
            'z' => o.zero = true,
            'm' => {},
            'c', 'C' => o.check = c,
            'k', 't', 'o', 'S', 'T' => {
                const v = if (k + 1 < arg.len) arg[k + 1 ..] else blk: {
                    if (i.* + 1 >= argv.len) return usage(
                        sh,
                        "option requires an argument -- '{c}'",
                        .{c},
                    );
                    i.* += 1;
                    break :blk argv[i.*];
                };
                switch (c) {
                    'k' => try o.keys.append(
                        a,
                        parseKey(v) orelse return usage(
                            sh,
                            "invalid number at field start: invalid count at start of '{s}'",
                            .{v},
                        ),
                    ),
                    't' => {
                        if (v.len > 1) {
                            const text = try a.print("sort: multi-character tab {s}{s}{s}\n", .{
                                "\u{2018}", v, "\u{2019}",
                            });
                            try sh.write(2, text);
                            return 2;
                        }
                        o.sep = if (v.len > 0) v[0] else null;
                    },
                    'o' => o.output = v,
                    else => {},
                }
                return null;
            },
            else => return usage(sh, "invalid option -- '{c}'", .{c}),
        }
    }
    return null;
}

/// Runs `sort` with its arguments.
pub fn sort(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(argv.len > 0);
    const a = sh.alloc();
    var o: Options = .{};
    var i: u32 = 1;
    var done = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (done or arg.len < 2 or arg[0] != '-') {
            try o.files.append(a, arg);
        } else if (std.mem.eql(u8, arg, "--")) {
            done = true;
        } else if (try option(sh, a, &o, argv, &i)) |status| return status;
    }
    if (o.files.items.len == 0) try o.files.append(a, "-");
    if (o.check != 0 and o.files.items.len > 1) {
        // GNU sort checks one file and names the first operand past it.
        const fmt = "sort: extra operand '{s}' not allowed with -{c}\n";
        try sh.write(2, try a.print(fmt, .{ o.files.items[1], o.check }));
        return 2;
    }
    const term: u8 = if (o.zero) 0 else '\n';
    var lines: std.ArrayList(Bytes) = .empty;
    for (o.files.items) |path| {
        const data = if (std.mem.eql(
            u8,
            path,
            "-",
        )) sh.takeInput() else sh.readPath(a, path) catch {
            const text = try a.print(
                "sort: cannot read: {s}: No such file or directory\n",
                .{path},
            );
            try sh.write(2, text);
            return 2;
        };
        try lines.ensureUnusedCapacity(a, scan.count(data, term) + 1);
        var it = std.mem.splitScalar(u8, data, term);
        while (it.next()) |line| {
            if (it.index == null and line.len == 0) break;
            lines.appendAssumeCapacity(line);
        }
    }
    var ctx: Ctx = .{ .a = a, .o = &o };
    assert(o.files.items.len > 0);
    if (o.check != 0) return check(sh, &ctx, lines.items);
    if (!try sortDecorated(a, lines.items, &o)) std.mem.sort(Bytes, lines.items, &ctx, Ctx.less);
    var total: usize = lines.items.len;
    for (lines.items) |line| total += line.len;
    const raw = a.rawAlloc(@max(total, 1), .@"1", @returnAddress()) orelse
        return error.OutOfMemory;
    var out: std.ArrayList(u8) = .initBuffer(raw[0..total]);
    for (lines.items, 0..) |line, k| {
        if (o.unique and k > 0 and ctx.compare(lines.items[k - 1], line) == 0) continue;
        out.appendSliceAssumeCapacity(line);
        out.appendAssumeCapacity(term);
    }
    if (o.output) |path| {
        sh.writePath(
            path,
            out.items,
            false,
        ) catch |e| return builtins.toolError(sh, "sort", path, e);
        return 0;
    }
    try sh.write(1, out.items);
    return 0;
}

/// A line's sort key computed once, beside the line's index: its number under `-n`, or else
/// its first eight bytes, big-endian. Sixteen bytes, so a radix pass moves little memory.
const Ranked = extern struct {
    rank: u64,
    index: u32,
    pad: u32 = 0,

    fn less(lines: []const Bytes, x: Ranked, y: Ranked) bool {
        if (x.rank != y.rank) return x.rank < y.rank;
        return std.mem.order(u8, lines[x.index], lines[y.index]) == .lt;
    }
};

comptime {
    assert(@sizeOf(Ranked) == 16);
    assert(@sizeOf(Bytes) <= @sizeOf(Ranked));
}

/// The bits of `v` as an integer in the same order. Zero of either sign maps to one value,
/// as the numeric comparison holds them equal.
fn numberRank(v: f64) u64 {
    const bits: u64 = @bitCast(if (v == 0) 0.0 else v);
    const sign: u64 = 1 << 63;
    return if (bits & sign != 0) ~bits else bits | sign;
}

/// The first eight bytes of `line`, big-endian, with zeros past its end.
fn headRank(line: Bytes) u64 {
    var bytes: [8]u8 = @splat(0);
    const n = @min(line.len, 8);
    @memcpy(bytes[0..n], line[0..n]);
    return std.mem.readInt(u64, &bytes, .big);
}

/// Sorts `items` by `rank` with a stable radix sort over its bytes, through `scratch`. A
/// byte that every rank shares costs no pass.
fn radixPass(items: []Ranked, scratch: []Ranked) void {
    assert(items.len == scratch.len);
    assert(items.len <= max_len);
    var counts: [8][256]u32 = @splat(@splat(0));
    for (items) |d| inline for (0..8) |b| {
        counts[b][@as(u8, @truncate(d.rank >> (b * 8)))] += 1;
    };
    var src = items;
    var dst = scratch;
    for (0..8) |b| {
        const shift: u6 = @intCast(b * 8);
        if (std.mem.findScalar(u32, &counts[b], @intCast(items.len)) != null) continue;
        var at: [256]u32 = undefined;
        var sum: u32 = 0;
        for (&at, counts[b]) |*slot, n| {
            slot.* = sum;
            sum += n;
        }
        for (src) |d| {
            const digit: u8 = @truncate(d.rank >> shift);
            dst[at[digit]] = d;
            at[digit] += 1;
        }
        std.mem.swap([]Ranked, &src, &dst);
    }
    if (src.ptr != items.ptr) @memcpy(items, src);
}

/// A run of `items` whose lines share their first `offset` bytes.
const Run = struct { start: u32, end: u32, offset: u32 };

/// Sorts `items` by `rank`, then each run of one rank. Under `bytes`, a large run whose
/// lines go on ranks again by its next eight bytes, as a most significant digit radix sort
/// does. Other runs take `Ranked.less`.
fn radixSort(
    a: Allocator,
    lines: []const Bytes,
    items: []Ranked,
    scratch: []Ranked,
    bytes: bool,
) Allocator.Error!void {
    assert(items.len == scratch.len);
    assert(items.len == lines.len);
    radixPass(items, scratch);
    var todo: std.ArrayList(Run) = .empty;
    try todo.append(a, .{ .start = 0, .end = @intCast(items.len), .offset = 0 });
    // Each run pushed is part of one pushed before it, eight bytes deeper.
    const bound = @as(u64, items.len) * (max_len / 8 + 1) + 1;
    var popped: u64 = 0;
    while (todo.pop()) |r| : (popped += 1) {
        assert(popped < bound);
        var start = r.start;
        while (start < r.end) {
            var end = start + 1;
            while (end < r.end and items[end].rank == items[start].rank) end += 1;
            const run = items[start..end];
            const offset = r.offset + 8;
            if (run.len < 2) {
                start = end;
                continue;
            }
            if (!bytes or run.len < 32 or ended(lines, run, offset)) {
                std.sort.pdq(Ranked, run, lines, Ranked.less);
            } else {
                for (run) |*d| {
                    const line = lines[d.index];
                    d.rank = headRank(line[@min(offset, line.len)..]);
                }
                radixPass(run, scratch[start..end]);
                try todo.append(a, .{ .start = start, .end = end, .offset = offset });
            }
            start = end;
        }
    }
}

/// Whether every line of `run` ends within its first `offset` bytes.
fn ended(lines: []const Bytes, run: []const Ranked, offset: u32) bool {
    assert(run.len > 0);
    assert(offset > 0);
    for (run) |d| if (lines[d.index].len > offset) return false;
    return true;
}

/// Sorts `lines` without keys by bytes, or by number with `-n`, with each key computed once
/// and an unstable sort. Returns false when the options need `Ctx.compare`. Ties left to the
/// unstable sort are equal lines, and `-r` reverses the whole order, as the full comparison
/// with its last resort does.
fn sortDecorated(a: Allocator, lines: []Bytes, o: *const Options) Allocator.Error!bool {
    assert(lines.len <= max_len);
    const g = o.global;
    if (o.keys.items.len != 0 or g.general or g.human or g.month or g.version) return false;
    if (g.random or g.dictionary or g.fold or g.printable) return false;
    // Lines of equal number differ in bytes, and `-s` and `-u` keep their input order.
    if (g.numeric and (o.stable or o.unique)) return false;
    const n = lines.len;
    // A raw buffer skips the fill that safe builds write over every new allocation.
    const raw = a.rawAlloc(n * 2 * @sizeOf(Ranked), .of(Ranked), @returnAddress()) orelse
        return error.OutOfMemory;
    const all: []Ranked = @as([*]Ranked, @ptrCast(@alignCast(raw)))[0 .. n * 2];
    const items = all[0..n];
    for (lines, items, 0..) |line, *d, k| d.* = .{
        .rank = if (g.numeric) numberRank(numeric(line)) else headRank(line),
        .index = @intCast(k),
    };
    try radixSort(a, lines, items, all[n..], !g.numeric);
    // The scratch half holds the lines in their new order, then they move back.
    const sorted: []Bytes = @as([*]Bytes, @ptrCast(all[n..].ptr))[0..n];
    for (items, 0..) |d, k| sorted[if (g.reverse) n - 1 - k else k] = lines[d.index];
    @memcpy(lines, sorted);
    return true;
}

fn check(sh: *Shell, ctx: *Ctx, lines: []const Bytes) Error!u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(ctx.o.check != 0);
    for (lines, 0..) |line, k| {
        if (k == 0) continue;
        const r = ctx.compare(lines[k - 1], line);
        assert(k > 0);
        if (r > 0 or (ctx.o.unique and r == 0)) {
            if (ctx.o.check == 'c') {
                const name = if (std.mem.eql(
                    u8,
                    ctx.o.files.items[0],
                    "-",
                )) "-" else ctx.o.files.items[0];
                try sh.write(
                    2,
                    try sh.alloc().print("sort: {s}:{d}: disorder: {s}\n", .{ name, k + 1, line }),
                );
            }
            return 1;
        }
    }
    return 0;
}
