//! `seq` as GNU coreutils 9.4 prints it ("seq invocation"): fixed decimals that follow the
//! operands, `-w`, `-s` and a `-f` printf format. Operands are exact decimals of up to 40
//! digits, so large integers stay exact, and the output streams into its pipe until the
//! reader closes it. An exact zero has no minus sign even where GNU rounds a negative residue.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const builtins = @import("builtins.zig");
const jobs = @import("jobs.zig");
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;
/// The longest slice the shell holds: its offsets and lengths fit in 32 bits.
const max_len = std.math.maxInt(u32);
/// The most bytes `seq` writes to a target other than a pipeline's pipe, as `yes` does.
const max_out = 64 << 20;
/// The most decimal places an operand keeps, so ten to that power fits in 64 bits.
const max_places = 18;
/// The largest coefficient, past every operand of `max_word` digits. Scaled by `max_places`
/// more places it stays far inside an i256, and so do the sums of two.
const max_coefficient = std.math.pow(i256, 10, max_word);
/// The longest operand.
const max_word = 40;

const Decimal = struct {
    coefficient: i256,
    places: u8,
    width: u8,

    fn parse(word: Bytes) ?Decimal {
        assert(word.len <= max_len);
        if (word.len == 0 or word.len > max_word) return null;
        const negative = word[0] == '-';
        const body = word[@intFromBool(negative or word[0] == '+')..];
        assert(body.len <= word.len);
        if (body.len == 0 or std.mem.eql(u8, body, ".")) return null;
        // An exponent scales the mantissa, as GNU seq reads `1e2` as 100.
        if (std.mem.findAny(u8, body, "eE")) |e| return exponent(negative, body[0..e], body[e + 1 ..]);
        return plain(negative, body);
    }

    fn plain(negative: bool, body: Bytes) ?Decimal {
        assert(body.len <= max_word);
        if (body.len == 0 or std.mem.eql(u8, body, ".")) return null;
        var point = false;
        var places: u8 = 0;
        var n: i256 = 0;
        for (body) |ch| {
            if (ch == '.' and !point) {
                point = true;
                continue;
            }
            if (!std.ascii.isDigit(ch)) return null;
            if (point) places += 1;
            if (places > max_places) return null;
            n = n * 10 + (ch - '0');
        }
        assert(n <= max_coefficient);
        const whole = body.len - places - @intFromBool(point);
        return .{
            .coefficient = if (negative) -n else n,
            .places = places,
            .width = @intCast(@max(whole, 1) + @intFromBool(negative)),
        };
    }

    fn exponent(negative: bool, mantissa: Bytes, power: Bytes) ?Decimal {
        assert(mantissa.len <= max_word);
        assert(power.len <= max_word);
        if (mantissa.len == 0 or power.len == 0 or power.len > 3) return null;
        const exp = std.fmt.parseInt(i8, power, 10) catch return null;
        const m = plain(false, mantissa) orelse return null;
        var coefficient = m.coefficient;
        var places: i32 = @as(i32, m.places) - exp;
        while (places < 0) : (places += 1) {
            coefficient *= 10;
            if (coefficient > max_coefficient) return null;
        }
        if (places > max_places) return null;
        var digits: u8 = 1;
        var rest = @divTrunc(coefficient, std.math.pow(i256, 10, @intCast(places)));
        while (rest >= 10) : (rest = @divTrunc(rest, 10)) digits += 1;
        return .{
            .coefficient = if (negative) -coefficient else coefficient,
            .places = @intCast(places),
            .width = digits + @intFromBool(negative),
        };
    }

    fn scaled(d: Decimal, places: u8) i256 {
        assert(places >= d.places);
        assert(places <= max_places);
        const factor = std.math.pow(i256, 10, places - d.places);
        return d.coefficient * factor;
    }
};

/// One printf directive of `-f`, with the literal text around it.
const Format = struct {
    prefix: Bytes = "",
    suffix: Bytes = "",
    conv: u8 = 'g',
    left: bool = false,
    zero: bool = false,
    plus: bool = false,
    space: bool = false,
    alt: bool = false,
    width: u32 = 0,
    precision: ?u32 = null,
};

const Options = struct {
    equal: bool = false,
    separator: Bytes = "\n",
    format: ?Bytes = null,
    operands: []const Bytes = &.{},
};

/// Prints the numbers from FIRST by INCREMENT to LAST, one per line. On a pipeline's pipe it
/// parks once the pipe holds enough unread, and goes on from the next number.
pub fn seq(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    assert(sh.frames.items.len <= interp.max_frames);
    var o: Options = .{};
    if (try options(sh, argv, &o)) |status| return status;
    const ops = o.operands;
    var numbers: [3]Decimal = undefined;
    for (ops, 0..) |word, k| {
        numbers[k] = Decimal.parse(word) orelse
            return usage(sh, "invalid floating point argument: ‘{s}’", word);
    }
    const first = if (ops.len > 1) numbers[0] else Decimal.parse("1").?;
    const step = if (ops.len == 3) numbers[1] else Decimal.parse("1").?;
    const last = numbers[ops.len - 1];
    if (step.coefficient == 0) {
        return usage(sh, "invalid Zero increment value: ‘{s}’", ops[1]);
    }
    const format: ?Format = if (o.format) |text| try parseFormat(sh, text) orelse
        return 1 else null;
    return write(sh, argv, .{
        .first = first,
        .step = step,
        .last = last,
        .equal = o.equal,
        .separator = o.separator,
        .format = format,
    });
}

fn usage(sh: *Shell, comptime fmt: Bytes, word: Bytes) Error!u8 {
    assert(word.len <= max_len);
    assert(fmt.len > 0);
    try sh.print(2, "seq: " ++ fmt ++ "\n", .{word});
    try sh.write(2, "Try 'seq --help' for more information.\n");
    return 1;
}

fn options(sh: *Shell, argv: []const Bytes, o: *Options) Error!?u8 {
    assert(argv.len > 0);
    assert(o.operands.len == 0);
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const a = argv[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        }
        if (a.len < 2 or a[0] != '-' or std.ascii.isDigit(a[1]) or a[1] == '.') break;
        if (std.mem.eql(u8, a, "-w") or std.mem.eql(u8, a, "--equal-width")) {
            o.equal = true;
            continue;
        }
        const long = std.mem.startsWith(u8, a, "--");
        const key: u8 = if (long) (if (std.mem.startsWith(u8, a, "--s")) 's' else 'f') else a[1];
        if (key != 's' and key != 'f') return try usage(sh, "invalid option -- '{s}'", a[1..2]);
        const value: ?Bytes = blk: {
            if (long) {
                if (std.mem.findScalar(u8, a, '=')) |eq| break :blk a[eq + 1 ..];
            } else if (a.len > 2) break :blk a[2..];
            i += 1;
            break :blk if (i < argv.len) argv[i] else null;
        };
        const v = value orelse return try usage(sh, "option requires an argument -- '{s}'", a);
        if (key == 's') o.separator = v else o.format = v;
    }
    o.operands = argv[@min(i, argv.len)..];
    if (o.operands.len == 0) return try usage(sh, "missing operand{s}", "");
    if (o.operands.len > 3) return try usage(sh, "extra operand ‘{s}’", o.operands[3]);
    if (o.equal and o.format != null) {
        try sh.write(2, "seq: format string may not be specified when printing equal " ++
            "width strings\nTry 'seq --help' for more information.\n");
        return 1;
    }
    return null;
}

/// Splits a `-f` format at its one directive, or reports why it has not exactly one.
fn parseFormat(sh: *Shell, text: Bytes) Error!?Format {
    assert(text.len <= max_len);
    var f: Format = .{};
    var found = false;
    var i: u32 = 0;
    var start: u32 = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] != '%') continue;
        if (i + 1 < text.len and text[i + 1] == '%') {
            i += 1;
            continue;
        }
        if (found) {
            try sh.print(2, "seq: format ‘{s}’ has too many % directives\n", .{text});
            return null;
        }
        found = true;
        f.prefix = text[0..i];
        i = directive(text, i + 1, &f);
        if (i >= text.len or std.mem.findScalar(u8, "aAeEfFgG", text[i]) == null) {
            const ch = if (i < text.len) text[i .. i + 1] else "";
            try sh.print(2, "seq: format ‘{s}’ has unknown %{s} directive\n", .{ text, ch });
            return null;
        }
        f.conv = text[i];
        start = i + 1;
    }
    if (!found) {
        try sh.print(2, "seq: format ‘{s}’ has no % directive\n", .{text});
        return null;
    }
    assert(start <= text.len);
    f.suffix = text[start..];
    return f;
}

/// Reads a directive's flags, width and precision from `at`, and returns the conversion's
/// offset.
fn directive(text: Bytes, at: u32, f: *Format) u32 {
    assert(at <= text.len);
    assert(f.width == 0);
    var i = at;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '-' => f.left = true,
        '0' => f.zero = true,
        '+' => f.plus = true,
        ' ' => f.space = true,
        '#' => f.alt = true,
        '\'' => {},
        else => break,
    };
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
        f.width = f.width *| 10 +| (text[i] - '0');
    }
    if (i < text.len and text[i] == '.') {
        i += 1;
        var p: u32 = 0;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
            p = p *| 10 +| (text[i] - '0');
        }
        f.precision = p;
    }
    return i;
}

const Plan = struct {
    first: Decimal,
    step: Decimal,
    last: Decimal,
    equal: bool,
    separator: Bytes,
    format: ?Format,
};

fn write(sh: *Shell, argv: []const Bytes, plan: Plan) Error!u8 {
    assert(plan.step.coefficient != 0);
    assert(plan.separator.len <= max_len);
    const from: u128 = if (sh.unpark(seq)) |r| r.offset else 0;
    const bounded = !jobs.writesStage(sh, 1);
    const places = @max(plan.first.places, plan.step.places);
    const common = @max(places, plan.last.places);
    const lo = plan.first.scaled(common);
    const hi = plan.last.scaled(common);
    const by = plan.step.scaled(common);
    const distance = hi - lo;
    if (if (by > 0) distance < 0 else distance > 0) return 0;
    // A run past this count never ends, so the clamp shows in no output.
    const count: u128 = @min(@abs(distance) / @abs(by) + 1, std.math.maxInt(u128));
    const width: u8 = if (plan.equal) @max(plan.first.width, plan.last.width) else 0;
    const scale = std.math.pow(u64, 10, places);
    const a = sh.alloc();
    var out: std.ArrayList(u8) = .empty;
    const step = plan.step.scaled(places);
    const start = plan.first.scaled(places);
    const plain = plan.format == null and places == 0 and width == 0;
    const narrow = hi <= std.math.maxInt(i128);
    if (plain and narrow and step == 1 and start >= 0 and std.mem.eql(u8, plan.separator, "\n")) {
        return countUp(sh, argv, .{ .first = @intCast(start), .count = count, .from = from });
    }
    assert(from < count);
    var n = start + step * @as(i256, @intCast(from));
    var written: u64 = 0;
    var i: u128 = from;
    while (i < count) : (i += 1) {
        if (i > 0) try out.appendSlice(a, plan.separator);
        if (plan.format) |f| {
            const v = toFloat(n) / @as(f64, @floatFromInt(scale));
            try formatted(a, &out, f, v);
        } else {
            if (n < 0) try out.append(a, '-');
            const pad = width -| @intFromBool(n < 0);
            // Most numbers fit 128 bits, which divide and print faster.
            if (std.math.cast(u128, @abs(n))) |m| {
                try decimal(a, &out, m, .{ .scale = scale, .places = places, .width = pad });
            } else try decimal(a, &out, @abs(n), .{ .scale = scale, .places = places, .width = pad });
        }
        n += step;
        if (out.items.len < 4096 and i + 1 < count) continue;
        written += out.items.len;
        try sh.write(1, out.items);
        out.clearRetainingCapacity();
        if (sh.signal == 13) return 141;
        if (i + 1 < count and jobs.writeBlocks(sh)) return park(sh, argv, i + 1);
        if (bounded and written > max_out) {
            try sh.write(2, "seq: output limit reached\n");
            return 1;
        }
    }
    assert(out.items.len == 0);
    try sh.write(1, "\n");
    return 0;
}

/// The float nearest to `n`. LLVM has no conversion from more than 128 bits for wasm32, so the
/// high bits convert, and a last bit stands for the bits below them.
fn toFloat(n: i256) f64 {
    if (std.math.cast(i128, n)) |small| return @floatFromInt(small);
    const low_bits = 72;
    const m = @abs(n);
    assert(m >> low_bits <= std.math.maxInt(u128));
    assert(m >> low_bits >= 1 << 54);
    const rest: u128 = @intFromBool(@as(u72, @truncate(m)) != 0);
    const high: f64 = @floatFromInt(@as(u128, @intCast(m >> low_bits)) | rest);
    return std.math.ldexp(if (n < 0) -high else high, low_bits);
}

/// Appends the magnitude `m`, counted in units of one in `scale`, padded to `width` digits
/// before its point.
fn decimal(
    a: std.mem.Allocator,
    out: *std.ArrayList(u8),
    m: anytype,
    form: struct { scale: u64, places: u8, width: u8 },
) Error!void {
    assert(form.scale > 0);
    assert(form.places <= max_places);
    try out.print(a, "{d:0>[1]}", .{ m / form.scale, form.width });
    if (form.places > 0) try out.print(a, ".{d:0>[1]}", .{ m % form.scale, form.places });
}

/// Parks `seq` on its full pipe, to go on from the number at index `next`.
fn park(sh: *Shell, argv: []const Bytes, next: u128) u8 {
    assert(next > 0);
    assert(sh.parking == null);
    sh.parking = .{ .tool = seq, .argv = argv, .offset = next };
    return 0;
}

/// The integers `countUp` writes: `count` from `first`, starting at index `from`.
const Run = struct { first: u128, count: u128, from: u128 };

/// Writes `count` integers from `first` up by one, each on its own line, from a decimal
/// counter incremented in place. It flushes at the same 4 KiB marks as `write`.
fn countUp(sh: *Shell, argv: []const Bytes, run: Run) Error!u8 {
    assert(run.count > 0);
    assert(run.from < run.count);
    assert(run.first <= std.math.maxInt(u128) - run.count);
    const bounded = !jobs.writesStage(sh, 1);
    const count = run.count;
    const at = run.first + run.from;
    var digits: [48]u8 = undefined;
    var start: usize = digits.len - std.fmt.count("{d}", .{at});
    _ = std.fmt.bufPrint(digits[start..], "{d}", .{at}) catch unreachable;
    var buf: [4096 + digits.len + 1]u8 = undefined;
    var len: usize = 0;
    var written: u64 = 0;
    var i: u128 = run.from;
    while (i < count) : (i += 1) {
        if (i > 0) {
            buf[len] = '\n';
            len += 1;
        }
        if (i > run.from) {
            var k = digits.len;
            while (k > start) {
                k -= 1;
                if (digits[k] != '9') {
                    digits[k] += 1;
                    break;
                }
                digits[k] = '0';
            } else {
                start -= 1;
                digits[start] = '1';
            }
        }
        const number = digits[start..];
        @memcpy(buf[len..][0..number.len], number);
        len += number.len;
        if (len < 4096 and i + 1 < count) continue;
        written += len;
        try sh.write(1, buf[0..len]);
        len = 0;
        if (sh.signal == 13) return 141;
        if (i + 1 < count and jobs.writeBlocks(sh)) return park(sh, argv, i + 1);
        if (bounded and written > max_out) {
            try sh.write(2, "seq: output limit reached\n");
            return 1;
        }
    }
    try sh.write(1, "\n");
    return 0;
}

/// Appends one value as C's printf writes it with the format's directive.
fn formatted(a: std.mem.Allocator, out: *std.ArrayList(u8), f: Format, v: f64) Error!void {
    assert(f.prefix.len <= max_len);
    assert(f.suffix.len <= max_len);
    try literal(a, out, f.prefix);
    const body = try builtins.formatFloat(a, @abs(v), f.conv, f.precision orelse 6, f.alt);
    const sign: Bytes = if (v < 0) "-" else if (f.plus) "+" else if (f.space) " " else "";
    const len: u32 = @intCast(sign.len + body.len);
    const fill = f.width -| len;
    if (!f.left and !f.zero) try out.appendNTimes(a, ' ', fill);
    try out.appendSlice(a, sign);
    if (!f.left and f.zero) try out.appendNTimes(a, '0', fill);
    try out.appendSlice(a, body);
    if (f.left) try out.appendNTimes(a, ' ', fill);
    try literal(a, out, f.suffix);
}

/// Appends a format's literal text, with each `%%` as one `%`.
fn literal(a: std.mem.Allocator, out: *std.ArrayList(u8), text: Bytes) Error!void {
    assert(text.len <= max_len);
    var i: u32 = 0;
    while (i < text.len) : (i += 1) {
        try out.append(a, text[i]);
        if (text[i] == '%' and i + 1 < text.len and text[i + 1] == '%') i += 1;
    }
    assert(i >= text.len);
}
