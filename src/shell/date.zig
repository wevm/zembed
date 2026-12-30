//! The `date` utility: GNU coreutils 9 `date`, its options, its `strftime` conversions with
//! flags and widths, its date strings for `-d`, and the time zones `TZ` names.
//!
//! The clock is the shell's (`sh.now`), so runs are reproducible. Time zones come from a
//! table of common names and POSIX `TZ` strings such as `EST5EDT`, with the US and EU
//! daylight saving rules in force since 2007 and 1996. A zone the table lacks reads as UTC.
const std = @import("std");
const assert = std.debug.assert;
const interp = @import("interp.zig");
const clock = @import("clock.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Shell = interp.Shell;
const Error = interp.Error;

const max_len = std.math.maxInt(u32);
const ns_per_s: i64 = 1_000_000_000;

/// The farthest a zone's standard time lies from UTC, in seconds.
const max_off = 24 * 3600 + 59 * 60;
/// The widest field a conversion pads to, so a format cannot take the shell's memory.
const max_width = 1 << 20;

/// A time zone: its standard and daylight offsets east of UTC in seconds, their names, and
/// the rule that switches between them.
const Zone = struct {
    std_off: i32 = 0,
    dst_off: i32 = 0,
    std_name: Bytes = "UTC",
    dst_name: Bytes = "",
    rule: enum { none, us, eu } = .none,
};

const named = std.StaticStringMap(Bytes).initComptime(.{
    .{ "America/New_York", "EST5EDT" },      .{ "US/Eastern", "EST5EDT" },
    .{ "America/Chicago", "CST6CDT" },       .{ "US/Central", "CST6CDT" },
    .{ "America/Denver", "MST7MDT" },        .{ "America/Phoenix", "MST7" },
    .{ "America/Los_Angeles", "PST8PDT" },   .{ "US/Pacific", "PST8PDT" },
    .{ "Europe/London", "GMT0BST,eu" },      .{ "Europe/Dublin", "GMT0IST,eu" },
    .{ "Europe/Berlin", "CET-1CEST,eu" },    .{ "Europe/Paris", "CET-1CEST,eu" },
    .{ "Europe/Madrid", "CET-1CEST,eu" },    .{ "Europe/Rome", "CET-1CEST,eu" },
    .{ "Europe/Amsterdam", "CET-1CEST,eu" }, .{ "CET", "CET-1CEST,eu" },
    .{ "Europe/Moscow", "MSK-3" },           .{ "Asia/Kolkata", "IST-5:30" },
    .{ "Asia/Calcutta", "IST-5:30" },        .{ "Asia/Tokyo", "JST-9" },
    .{ "Asia/Shanghai", "CST-8" },           .{ "Asia/Singapore", "+08-8" },
    .{ "Australia/Sydney", "AEST-10" },      .{ "UTC", "UTC0" },
    .{ "Etc/UTC", "UTC0" },                  .{ "GMT", "GMT0" },
});

/// Reads a zone name or a POSIX `TZ` string: NAME OFFSET [DSTNAME][,eu].
fn zone(tz: Bytes) Zone {
    assert(tz.len <= max_len);
    const spec = named.get(tz) orelse tz;
    var i: u32 = 0;
    while (i < spec.len and (std.ascii.isAlphabetic(spec[i]) or spec[i] == '+')) i += 1;
    if (i == 0 or i == spec.len) return .{};
    var z: Zone = .{ .std_name = spec[0..i] };
    var sign: i32 = -1;
    if (spec[i] == '-' or spec[i] == '+') {
        sign = if (spec[i] == '-') 1 else -1;
        i += 1;
    }
    var hours: i32 = 0;
    while (i < spec.len and std.ascii.isDigit(spec[i])) : (i += 1) {
        hours = hours *| 10 +| (spec[i] - '0');
    }
    var minutes: i32 = 0;
    if (i < spec.len and spec[i] == ':') {
        i += 1;
        while (i < spec.len and std.ascii.isDigit(spec[i])) : (i += 1) {
            minutes = minutes *| 10 +| (spec[i] - '0');
        }
    }
    // glibc caps an offset at 24 hours and 59 minutes.
    z.std_off = sign * (@min(hours, 24) * 3600 + @min(minutes, 59) * 60);
    z.dst_off = z.std_off;
    const start = i;
    while (i < spec.len and std.ascii.isAlphabetic(spec[i])) i += 1;
    if (i > start) {
        z.dst_name = spec[start..i];
        z.dst_off = z.std_off + 3600;
        z.rule = if (std.mem.endsWith(u8, spec, ",eu")) .eu else .us;
    }
    assert(z.std_name.len > 0);
    return z;
}

/// The last second GNU date prints, whose year less 1900 fills a C int. A time further from
/// the epoch than this is out of range.
const max_secs = 67_768_036_191_676_799;
/// The largest year, month, day, hour, minute or second a date takes. The product of two such
/// fields and a day's seconds stays inside 64 bits.
const max_field = 1 << 36;

/// The seconds since the epoch of the local date and time `f`, or null when a field or the
/// time is out of range.
fn wallOf(f: Fields) ?i64 {
    inline for (@typeInfo(Fields).@"struct".field_names) |name| {
        if (@abs(@field(f, name)) > max_field) return null;
    }
    const wall = daysFrom(f.year, f.month, f.day) * 86400 + f.hour * 3600 + f.minute * 60 + f.second;
    return inRange(wall);
}

fn inRange(t: i64) ?i64 {
    return if (@abs(t) <= max_secs) t else null;
}

/// The day of the `n`th Sunday of a month (0 for the last), as days since the epoch.
fn sunday(year: i64, month: u8, n: u8) i64 {
    assert(month >= 1);
    assert(month <= 12);
    assert(n <= 5);
    if (n == 0) {
        const next = if (month == 12) daysFrom(year + 1, 1, 1) else daysFrom(year, month + 1, 1);
        const last = next - 1;
        return last - @mod(last + 4, 7);
    }
    const first = daysFrom(year, month, 1);
    const to_sunday = @mod(7 - @mod(first + 4, 7), 7);
    return first + to_sunday + 7 * @as(i64, n - 1);
}

/// Days since the epoch of a date, where a month outside 1 to 12 carries into the year and
/// a day outside its month into the months around it.
fn daysFrom(year: i64, month: i64, day: i64) i64 {
    assert(@abs(year) <= max_field);
    assert(@abs(month) <= max_field + 12);
    const y0 = year + @divFloor(month - 1, 12);
    const m = @mod(month - 1, 12) + 1;
    const y = if (m <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const doy = @divFloor(153 * (if (m > 2) m - 3 else m + 9) + 2, 5) + day - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// Whether daylight saving time holds at `t`, seconds since the epoch.
fn daylight(z: Zone, t: i64) bool {
    assert(z.std_name.len > 0);
    if (z.rule == .none) return false;
    const year = clock.civil(t + z.std_off).year;
    if (z.rule == .eu) {
        const start = sunday(year, 3, 0) * 86400 + 3600;
        const end = sunday(year, 10, 0) * 86400 + 3600;
        return t >= start and t < end;
    }
    const start = sunday(year, 3, 2) * 86400 + 7200 - z.std_off;
    const end = sunday(year, 11, 1) * 86400 + 7200 - z.dst_off;
    assert(start < end);
    return t >= start and t < end;
}

/// The offset east of UTC and the zone's name at `t`.
const Local = struct { off: i32, name: Bytes };

fn local(z: Zone, t: i64) Local {
    assert(z.std_name.len > 0);
    assert(t > std.math.minInt(i64) / 2);
    if (daylight(z, t)) return .{ .off = z.dst_off, .name = z.dst_name };
    return .{ .off = z.std_off, .name = z.std_name };
}

/// The instant a local time names in a zone.
fn fromLocal(z: Zone, wall: i64) i64 {
    assert(z.std_name.len > 0);
    const guess = wall - z.std_off;
    if (daylight(z, guess - (z.dst_off - z.std_off))) return wall - z.dst_off;
    assert(@abs(z.std_off) <= max_off);
    return guess;
}

/// The fields of a time a conversion reads.
const Moment = struct { t: i64, ns: i64, off: i32, name: Bytes };

/// Appends `fmt` with each conversion replaced, with GNU's flags and widths.
fn format(a: Allocator, out: *std.ArrayList(u8), fmt: Bytes, m: Moment) Error!void {
    assert(fmt.len <= max_len);
    var i: u32 = 0;
    while (i < fmt.len) : (i += 1) {
        if (fmt[i] != '%' or i + 1 >= fmt.len) {
            try out.append(a, fmt[i]);
            continue;
        }
        var spec: Spec = .{};
        i += 1;
        while (i < fmt.len and std.mem.indexOfScalar(u8, "-_0^#", fmt[i]) != null) : (i += 1) {
            spec.flag = switch (fmt[i]) {
                '^' => blk: {
                    spec.upper = true;
                    break :blk spec.flag;
                },
                '#' => blk: {
                    spec.swap = true;
                    break :blk spec.flag;
                },
                else => fmt[i],
            };
        }
        while (i < fmt.len and std.ascii.isDigit(fmt[i])) : (i += 1) {
            spec.width = @min(spec.width * 10 + (fmt[i] - '0'), max_width);
        }
        while (i < fmt.len and fmt[i] == ':') : (i += 1) spec.colons = @min(spec.colons + 1, 8);
        if (i >= fmt.len) break;
        try convert(a, out, fmt[i], spec, m);
    }
    assert(out.items.len <= max_len);
}

const Spec = struct {
    flag: u8 = 0,
    width: u32 = 0,
    colons: u8 = 0,
    upper: bool = false,
    swap: bool = false,
};

/// Appends one conversion: text or a number padded to its width.
fn convert(a: Allocator, out: *std.ArrayList(u8), c: u8, spec: Spec, m: Moment) Error!void {
    assert(spec.width <= max_len);
    assert(m.ns < ns_per_s);
    const local_t = m.t + m.off;
    const t = clock.civil(local_t);
    const expands = if (c == '%') null else composite(c);
    if (expands) |parts| {
        var nested: std.ArrayList(u8) = .empty;
        try format(a, &nested, parts, m);
        return text(a, out, nested.items, spec);
    }
    const hour12: i64 = if (t.hour % 12 == 0) 12 else t.hour % 12;
    const week = isoWeek(t.year, t.yday, t.weekday);
    const n: ?Num = switch (c) {
        'Y' => .{ .v = t.year, .w = 4 },
        'C' => .{ .v = @divFloor(t.year, 100), .w = 2 },
        'y' => .{ .v = @mod(t.year, 100), .w = 2 },
        'G' => .{ .v = week.year, .w = 4 },
        'g' => .{ .v = @mod(week.year, 100), .w = 2 },
        'm' => .{ .v = t.month, .w = 2 },
        'd' => .{ .v = t.day, .w = 2 },
        'e' => .{ .v = t.day, .w = 2, .pad = ' ' },
        'H' => .{ .v = t.hour, .w = 2 },
        'k' => .{ .v = t.hour, .w = 2, .pad = ' ' },
        'I' => .{ .v = hour12, .w = 2 },
        'l' => .{ .v = hour12, .w = 2, .pad = ' ' },
        'M' => .{ .v = t.minute, .w = 2 },
        'S' => .{ .v = t.second, .w = 2 },
        'j' => .{ .v = @as(i64, t.yday) + 1, .w = 3 },
        'u' => .{ .v = if (t.weekday == 0) 7 else t.weekday, .w = 1 },
        'w' => .{ .v = t.weekday, .w = 1 },
        'U' => .{ .v = @divFloor(@as(i64, t.yday) + 7 - t.weekday, 7), .w = 2 },
        'W' => .{
            .v = @divFloor(@as(i64, t.yday) + 7 - @mod(@as(i64, t.weekday) + 6, 7), 7),
            .w = 2,
        },
        'V' => .{ .v = week.week, .w = 2 },
        'q' => .{ .v = @divFloor(@as(i64, t.month) - 1, 3) + 1, .w = 1 },
        's' => .{ .v = m.t, .w = 1 },
        else => null,
    };
    if (n) |num| return number(a, out, num, spec);
    try named_conversion(a, out, c, spec, m, t);
}

const Num = struct { v: i64, w: u32, pad: u8 = '0' };

fn number(a: Allocator, out: *std.ArrayList(u8), num: Num, spec: Spec) Error!void {
    assert(num.w > 0);
    assert(spec.width <= max_len);
    const pad: u8 = switch (spec.flag) {
        '-' => 0,
        '_' => ' ',
        '0' => '0',
        else => num.pad,
    };
    const digits = try a.print("{d}", .{@abs(num.v)});
    const width = if (spec.width > 0) spec.width else num.w;
    const sign: Bytes = if (num.v < 0) "-" else "";
    const fill = width -| @as(u32, @intCast(digits.len + sign.len));
    if (pad == ' ') try out.appendNTimes(a, ' ', fill);
    try out.appendSlice(a, sign);
    if (pad == '0') try out.appendNTimes(a, '0', fill);
    try out.appendSlice(a, digits);
}

/// Appends text, upper- or swap-cased and padded with spaces to the width.
fn text(a: Allocator, out: *std.ArrayList(u8), s: Bytes, spec: Spec) Error!void {
    assert(s.len <= max_len);
    assert(spec.width <= max_len);
    if (spec.width > s.len and spec.flag != '-') {
        try out.appendNTimes(
            a,
            if (spec.flag == '0') '0' else ' ',
            spec.width - @as(u32, @intCast(s.len)),
        );
    }
    const start = out.items.len;
    try out.appendSlice(a, s);
    const added = out.items[start..];
    if (spec.upper) {
        for (added) |*ch| ch.* = std.ascii.toUpper(ch.*);
    } else if (spec.swap) {
        const all_upper = for (added) |ch| {
            if (std.ascii.isLower(ch)) break false;
        } else true;
        for (added) |*ch| ch.* = if (all_upper) std.ascii.toLower(
            ch.*,
        ) else std.ascii.toUpper(ch.*);
    }
}

fn named_conversion(
    a: Allocator,
    out: *std.ArrayList(u8),
    c: u8,
    spec: Spec,
    m: Moment,
    t: clock.Civil,
) Error!void {
    assert(t.month >= 1);
    assert(m.name.len <= max_len);
    const s: Bytes = switch (c) {
        'a' => clock.day_names[t.weekday][0..3],
        'A' => clock.day_names[t.weekday],
        'b', 'h' => clock.month_names[t.month - 1][0..3],
        'B' => clock.month_names[t.month - 1],
        'p' => if (t.hour < 12) "AM" else "PM",
        'P' => if (t.hour < 12) "am" else "pm",
        'Z' => m.name,
        'z' => try offset(a, m.off, spec.colons),
        'N' => blk: {
            const all = try a.print("{d:0>9}", .{@as(u64, @intCast(m.ns))});
            break :blk all[0..@min(if (spec.width > 0) spec.width else 9, 9)];
        },
        'n' => "\n",
        't' => "\t",
        '%' => "%",
        else => try a.print("%{c}", .{c}),
    };
    var plain = spec;
    if (c == 'N') plain.width = 0;
    try text(a, out, s, plain);
}

fn offset(a: Allocator, off: i32, colons: u8) Error!Bytes {
    assert(colons <= 8);
    assert(@abs(off) <= max_off + 3600);
    const sign: u8 = if (off < 0) '-' else '+';
    const abs: u32 = @abs(off);
    const h = abs / 3600;
    const mins = abs / 60 % 60;
    const secs = abs % 60;
    return switch (colons) {
        0 => a.print("{c}{d:0>2}{d:0>2}", .{ sign, h, mins }),
        1 => a.print("{c}{d:0>2}:{d:0>2}", .{ sign, h, mins }),
        2 => a.print("{c}{d:0>2}:{d:0>2}:{d:0>2}", .{ sign, h, mins, secs }),
        else => if (mins == 0 and secs == 0)
            a.print("{c}{d:0>2}", .{ sign, h })
        else
            a.print("{c}{d:0>2}:{d:0>2}", .{ sign, h, mins }),
    };
}

fn composite(c: u8) ?Bytes {
    assert(c != 0);
    assert(c != '%');
    return switch (c) {
        'F' => "%Y-%m-%d",
        'T', 'X' => "%H:%M:%S",
        'D', 'x' => "%m/%d/%y",
        'R' => "%H:%M",
        'r' => "%I:%M:%S %p",
        'c' => "%a %b %e %H:%M:%S %Y",
        else => null,
    };
}

const Iso = struct { year: i64, week: i64 };

/// The ISO 8601 week and its year: weeks start on Monday, and week 1 holds a Thursday.
fn isoWeek(year: i64, yday: u16, weekday: u8) Iso {
    assert(weekday < 7);
    assert(yday < 366);
    const wd: i64 = if (weekday == 0) 7 else weekday;
    const week = @divFloor(@as(i64, yday) - wd + 10, 7);
    if (week < 1) {
        const prev = year - 1;
        const prev_days: i64 = if (isLeap(prev)) 366 else 365;
        return .{ .year = prev, .week = @divFloor(@as(i64, yday) + prev_days - wd + 10, 7) };
    }
    const days: i64 = if (isLeap(year)) 366 else 365;
    if (week == 53 and @as(i64, yday) - wd + 4 >= days) return .{ .year = year + 1, .week = 1 };
    return .{ .year = year, .week = week };
}

/// Whether `y` is a Gregorian leap year. Any year a time reaches is valid: GNU date prints
/// years past 1,000,000.
fn isLeap(y: i64) bool {
    return @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
}

/// What a date string sets: absolute fields, an explicit offset, and relative items.
const Parsed = struct {
    year: ?i64 = null,
    month: ?i64 = null,
    day: ?i64 = null,
    hour: ?i64 = null,
    minute: i64 = 0,
    second: i64 = 0,
    ns: i64 = 0,
    off: ?i32 = null,
    epoch: ?i64 = null,
    rel_months: i64 = 0,
    rel_days: i64 = 0,
    rel_secs: i64 = 0,
    weekday: ?u8 = null,
};

const zone_names = std.StaticStringMap(i32).initComptime(.{
    .{ "UTC", 0 },         .{ "GMT", 0 },         .{ "Z", 0 },           .{ "UT", 0 },
    .{ "EST", -5 * 3600 }, .{ "EDT", -4 * 3600 }, .{ "CST", -6 * 3600 }, .{ "CDT", -5 * 3600 },
    .{ "MST", -7 * 3600 }, .{ "MDT", -6 * 3600 }, .{ "PST", -8 * 3600 }, .{ "PDT", -7 * 3600 },
    .{ "CET", 3600 },      .{ "CEST", 7200 },     .{ "BST", 3600 },      .{ "JST", 9 * 3600 },
});

const units = std.StaticStringMap(i64).initComptime(.{
    .{ "second", 1 },   .{ "sec", 1 },      .{ "minute", 60 }, .{ "min", 60 },
    .{ "hour", 3600 },  .{ "day", -1 },     .{ "week", -7 },   .{ "fortnight", -14 },
    .{ "month", -100 }, .{ "year", -1200 },
});

fn lower(a: Allocator, s: Bytes) Error!Bytes {
    assert(s.len <= max_len);
    const out = try a.dupe(u8, s);
    for (out) |*c| c.* = std.ascii.toLower(c.*);
    assert(out.len == s.len);
    return out;
}

fn monthOf(word: Bytes) ?i64 {
    assert(word.len <= max_len);
    assert(clock.month_names.len == 12);
    if (word.len < 3) return null;
    for (clock.month_names, 1..) |name, k| {
        if (std.ascii.startsWithIgnoreCase(name, word)) return @intCast(k);
    }
    return null;
}

fn dayOf(word: Bytes) ?u8 {
    assert(word.len <= max_len);
    assert(clock.day_names.len == 7);
    if (word.len < 3) return null;
    for (clock.day_names, 0..) |name, k| {
        if (std.ascii.startsWithIgnoreCase(name, word)) return @intCast(k);
    }
    return null;
}

/// Adds a relative item: `count` of `unit`, where a negative unit counts days or months.
fn relative(p: *Parsed, count: i64, unit: i64) void {
    assert(unit != 0);
    assert(count > std.math.minInt(i64));
    // `resolve` refuses a sum out of range, so a saturated one names no date.
    if (unit == -100) p.rel_months +|= count else if (unit == -1200) {
        p.rel_months +|= count *| 12;
    } else if (unit < 0) p.rel_days +|= count *| -unit else p.rel_secs +|= count *| unit;
}

fn unitOf(word: Bytes) ?i64 {
    assert(word.len <= max_len);
    assert(units.has("day"));
    if (units.get(word)) |u| return u;
    if (word.len > 1 and word[word.len - 1] == 's') return units.get(word[0 .. word.len - 1]);
    return null;
}

/// Reads `H:MM[:SS[.frac]]`, with an optional `am` or `pm`. Returns false on bad input.
fn clockTime(p: *Parsed, word: Bytes) bool {
    assert(word.len <= max_len);
    assert(p.minute >= 0);
    var rest = word;
    var meridian: u8 = 0;
    if (std.ascii.endsWithIgnoreCase(rest, "am") or std.ascii.endsWithIgnoreCase(rest, "pm")) {
        meridian = std.ascii.toLower(rest[rest.len - 2]);
        rest = rest[0 .. rest.len - 2];
    }
    var it = std.mem.splitScalar(u8, rest, ':');
    const h = std.fmt.parseInt(i64, it.next() orelse return false, 10) catch return false;
    const mins = if (it.next()) |s| std.fmt.parseInt(i64, s, 10) catch return false else 0;
    var secs: i64 = 0;
    if (it.next()) |s| {
        const dot = std.mem.indexOfAny(u8, s, ".,") orelse s.len;
        secs = std.fmt.parseInt(i64, s[0..dot], 10) catch return false;
        if (dot < s.len) p.ns = fraction(s[dot + 1 ..]);
    }
    if (h < 0 or h > 24 or mins < 0 or mins > 59 or secs < 0 or secs > 60) return false;
    p.hour = if (meridian == 'p' and h < 12) h + 12 else if (meridian == 'a' and h == 12) 0 else h;
    p.minute = mins;
    p.second = secs;
    return true;
}

fn fraction(s: Bytes) i64 {
    assert(s.len <= max_len);
    var ns: i64 = 0;
    for (0..9) |k| {
        const d: i64 = if (k < s.len and std.ascii.isDigit(s[k])) s[k] - '0' else 0;
        ns = ns * 10 + d;
    }
    assert(ns < ns_per_s);
    return ns;
}

/// Reads `YYYY-MM-DD[THH:MM[:SS]][Z|+HH:MM]` or `YYYYMMDD`.
fn calendar(p: *Parsed, word: Bytes) bool {
    assert(word.len <= max_len);
    assert(p.ns >= 0);
    if (word.len == 8 and allDigits(word)) {
        p.year = std.fmt.parseInt(i64, word[0..4], 10) catch return false;
        p.month = std.fmt.parseInt(i64, word[4..6], 10) catch return false;
        p.day = std.fmt.parseInt(i64, word[6..8], 10) catch return false;
        return true;
    }
    if (word.len < 10 or word[4] != '-' or word[7] != '-') return false;
    p.year = std.fmt.parseInt(i64, word[0..4], 10) catch return false;
    p.month = std.fmt.parseInt(i64, word[5..7], 10) catch return false;
    p.day = std.fmt.parseInt(i64, word[8..10], 10) catch return false;
    if (p.month.? < 1 or p.month.? > 12 or p.day.? < 1 or p.day.? > 31) return false;
    if (word.len == 10) return true;
    if (word[10] != 'T' and word[10] != 't') return false;
    var rest = word[11..];
    const z = std.mem.indexOfAny(u8, rest, "Zz+-") orelse rest.len;
    if (!clockTime(p, rest[0..z])) return false;
    rest = rest[z..];
    if (rest.len == 0) return true;
    p.off = numericZone(rest) orelse return false;
    return true;
}

/// Reads `YYYY/MM/DD`, `MM/DD/YY[YY]` or `MM/DD`, as parse_datetime's tUNUMBER `/` rules do:
/// a first number of four digits is the year. A two-digit year below 69 is in the 2000s.
fn slashDate(p: *Parsed, word: Bytes) bool {
    assert(word.len <= max_len);
    assert(p.ns >= 0);
    var parts: [3]Bytes = undefined;
    var n: u32 = 0;
    var it = std.mem.splitScalar(u8, word, '/');
    while (it.next()) |part| : (n += 1) {
        if (n == 3 or !allDigits(part)) return false;
        parts[n] = part;
    }
    if (n < 2) return false;
    var nums: [3]i64 = .{ 0, 0, 0 };
    for (parts[0..n], 0..) |part, k| nums[k] = std.fmt.parseInt(i64, part, 10) catch return false;
    const year_first = n == 3 and parts[0].len >= 4;
    const month = if (year_first) nums[1] else nums[0];
    const day = if (year_first) nums[2] else nums[1];
    if (month < 1 or month > 12 or day < 1 or day > 31) return false;
    p.month = month;
    p.day = day;
    if (n == 2) return true;
    const year = if (year_first) nums[0] else nums[2];
    const short = !year_first and parts[2].len <= 2;
    p.year = if (short) year + @as(i64, if (year < 69) 2000 else 1900) else year;
    return true;
}

fn allDigits(s: Bytes) bool {
    assert(s.len <= max_len);
    assert(s.len < max_len);
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return s.len > 0;
}

/// Reads `Z`, `+HH`, `+HHMM` or `+HH:MM` as seconds east of UTC.
fn numericZone(s: Bytes) ?i32 {
    assert(s.len <= max_len);
    assert(s.len < max_len);
    if (s.len == 1 and (s[0] == 'Z' or s[0] == 'z')) return 0;
    if (s.len < 3 or (s[0] != '+' and s[0] != '-')) return null;
    const digits = std.mem.trim(u8, s[1..], " ");
    var buf: [4]u8 = undefined;
    var n: u32 = 0;
    for (digits) |c| {
        if (c == ':') continue;
        if (!std.ascii.isDigit(c) or n >= 4) return null;
        buf[n] = c;
        n += 1;
    }
    if (n != 2 and n != 4) return null;
    const h = std.fmt.parseInt(i32, buf[0..2], 10) catch return null;
    const m = if (n == 4) std.fmt.parseInt(i32, buf[2..4], 10) catch return null else 0;
    const v = h * 3600 + m * 60;
    return if (s[0] == '-') -v else v;
}

/// Reads a GNU date string into `p`. Returns false when a word means nothing.
fn parseString(a: Allocator, input: Bytes, p: *Parsed) Error!bool {
    assert(input.len <= max_len);
    assert(p.epoch == null);
    var words: std.ArrayList(Bytes) = .empty;
    var it = std.mem.tokenizeAny(u8, input, " \t,");
    while (it.next()) |w| try words.append(a, w);
    const list = words.items;
    var i: u32 = 0;
    while (i < list.len) : (i += 1) {
        const w = list[i];
        const next = if (i + 1 < list.len) try lower(a, list[i + 1]) else "";
        const lw = try lower(a, w);
        if (w[0] == '@') {
            const dot = std.mem.indexOfScalar(u8, w, '.') orelse w.len;
            p.epoch = std.fmt.parseInt(i64, w[1..dot], 10) catch return false;
            if (dot < w.len) p.ns = fraction(w[dot + 1 ..]);
            continue;
        }
        if (calendar(p, w) or slashDate(p, w)) continue;
        if (std.mem.indexOfScalar(u8, w, ':') != null or isMeridian(lw)) {
            if (!clockTime(p, w)) return false;
            if (meridianWord(p, next)) {
                i += 1;
            } else if (numericZone(next)) |off| {
                p.off = off;
                i += 1;
            }
            continue;
        }
        if (zone_names.get(w)) |off| {
            p.off = off;
            continue;
        }
        if (eql(lw, "now") or eql(lw, "today")) continue;
        if (eql(lw, "yesterday") or eql(lw, "tomorrow")) {
            p.rel_days +|= if (eql(lw, "yesterday")) -1 else 1;
            continue;
        }
        if (eql(lw, "ago")) {
            p.rel_months = 0 -| p.rel_months;
            p.rel_days = 0 -| p.rel_days;
            p.rel_secs = 0 -| p.rel_secs;
            continue;
        }
        if (eql(lw, "next") or eql(lw, "last") or eql(lw, "this")) {
            const n: i64 = if (eql(lw, "next")) 1 else if (eql(lw, "last")) -1 else 0;
            if (dayOf(next)) |d| {
                p.weekday = d;
                if (n < 0) p.rel_days -|= 7;
                i += 1;
                continue;
            }
            const u = unitOf(next) orelse return false;
            relative(p, n, u);
            i += 1;
            continue;
        }
        if (quantity(p, list, &i, lw, next)) continue;
        if (monthOf(lw)) |m| {
            p.month = m;
            continue;
        }
        if (dayOf(lw)) |d| {
            p.weekday = d;
            continue;
        }
        return false;
    }
    return true;
}

/// Applies a meridian that follows the time as its own word, as in `12:00 AM`.
fn meridianWord(p: *Parsed, word: Bytes) bool {
    assert(word.len <= max_len);
    if (!eql(word, "am") and !eql(word, "pm")) return false;
    const h = p.hour orelse return false;
    if (h > 12) return false;
    assert(h <= 12);
    p.hour = @mod(h, 12) + @as(i64, if (word[0] == 'p') 12 else 0);
    return true;
}

fn isMeridian(w: Bytes) bool {
    assert(w.len <= max_len);
    assert(w.len < max_len);
    if (w.len < 3 or !std.ascii.isDigit(w[0])) return false;
    return std.mem.endsWith(u8, w, "am") or std.mem.endsWith(u8, w, "pm");
}

fn eql(a: Bytes, b: Bytes) bool {
    assert(a.len <= max_len);
    assert(b.len <= max_len);
    return std.mem.eql(u8, a, b);
}

/// Reads a number: a relative item with its unit, or a day or year of the date.
fn quantity(p: *Parsed, list: []const Bytes, i: *u32, lw: Bytes, next: Bytes) bool {
    assert(i.* < list.len);
    var sign: i64 = 1;
    var digits = lw;
    var after = next;
    var used: u32 = 0;
    if (eql(lw, "+") or eql(lw, "-")) {
        sign = if (lw[0] == '-') -1 else 1;
        digits = next;
        after = if (i.* + 2 < list.len) list[i.* + 2] else "";
        used = 1;
    } else if (lw.len > 1 and (lw[0] == '+' or lw[0] == '-')) {
        sign = if (lw[0] == '-') -1 else 1;
        digits = lw[1..];
    }
    if (!allDigits(digits)) return false;
    const n = std.fmt.parseInt(i64, digits, 10) catch return false;
    var lower_buf: [16]u8 = undefined;
    const unit_word = std.ascii.lowerString(
        lower_buf[0..@min(after.len, 16)],
        after[0..@min(after.len, 16)],
    );
    if (unitOf(unit_word)) |u| {
        relative(p, sign * n, u);
        i.* += used + 1;
        return true;
    }
    if (used > 0 or sign < 0) return false;
    if (digits.len == 4 and p.year == null and (p.month != null or p.day != null)) {
        p.year = n;
    } else if (p.day == null and n >= 1 and n <= 31) {
        p.day = n;
    } else if (p.year == null) p.year = n else return false;
    assert(n >= 0);
    return true;
}

/// The instant in nanoseconds a `-d` date string names from `now`, in the zone TZ names,
/// as GNU touch reads it with parse_datetime. Null when the string names no date.
pub fn instantOf(sh: *Shell, input: Bytes, now: i64) Error!?i64 {
    assert(input.len <= max_len);
    assert(sh.frames.items.len <= interp.max_frames);
    var p: Parsed = .{};
    if (!try parseString(sh.alloc(), input, &p)) return null;
    const z = zone(sh.scalar("TZ") orelse "UTC");
    const t = resolve(p, @divFloor(now, ns_per_s), z) orelse return null;
    const timed = p.epoch != null or p.hour != null or p.year != null or p.day != null;
    // A volume keeps times in 64-bit nanoseconds, from 1677 to 2262.
    const ns = std.math.mul(i64, t, ns_per_s) catch return null;
    return std.math.add(i64, ns, if (timed) p.ns else @mod(now, ns_per_s)) catch null;
}

/// The instant a parsed date string names, from `now` in zone `z`, or null when it is out of
/// range.
fn resolve(p: Parsed, now: i64, z: Zone) ?i64 {
    assert(@abs(now) <= max_secs);
    const secs_on = inRange(p.rel_secs) orelse return null;
    if (@abs(p.rel_months) > max_field or @abs(p.rel_days) > max_field) return null;
    if (p.epoch) |e| {
        const from = inRange(e) orelse return null;
        return inRange(from + secs_on + p.rel_days * 86400);
    }
    const base = clock.civil(now + local(z, now).off);
    const dated = p.year != null or p.month != null or p.day != null;
    const year = p.year orelse base.year;
    const month = (p.month orelse base.month) + p.rel_months;
    var day = (p.day orelse base.day) + p.rel_days;
    if (!dated) if (p.weekday) |w| {
        day += @mod(@as(i64, w) - base.weekday + 7, 7);
    };
    const timed = p.hour != null or dated;
    const wall = wallOf(.{
        .year = year,
        .month = month,
        .day = day,
        .hour = if (timed) p.hour orelse 0 else base.hour,
        .minute = if (timed) p.minute else base.minute,
        .second = if (timed) p.second else base.second,
    }) orelse return null;
    const t = if (p.off) |off| wall - off else fromLocal(z, wall);
    return inRange(t + secs_on);
}

const Options = struct {
    utc: bool = false,
    date: ?Bytes = null,
    reference: ?Bytes = null,
    format: ?Bytes = null,
    /// `-I`, `--rfc-3339` and `-R`: the format each stands for.
    preset: ?Bytes = null,
    extra: ?Bytes = null,
    /// BSD's `-j`, `-f FORMAT` and the `-v` adjustments, in order.
    no_set: bool = false,
    input: ?Bytes = null,
    adjust: [max_adjust]Bytes = undefined,
    adjusts: u32 = 0,
};

const max_adjust = 16;

fn usageError(sh: *Shell, comptime fmt: Bytes, args: anytype) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    assert(fmt.len > 0);
    const message = sh.alloc().print("date: " ++ fmt ++ "\n", args) catch return 1;
    sh.write(2, message) catch {};
    sh.write(2, "Try 'date --help' for more information.\n") catch {};
    return 1;
}

fn iso(spec: Bytes) ?Bytes {
    assert(spec.len <= max_len);
    const table = std.StaticStringMap(Bytes).initComptime(.{
        .{ "", "%Y-%m-%d" },                    .{ "date", "%Y-%m-%d" },
        .{ "hours", "%Y-%m-%dT%H%:z" },         .{ "minutes", "%Y-%m-%dT%H:%M%:z" },
        .{ "seconds", "%Y-%m-%dT%H:%M:%S%:z" }, .{ "ns", "%Y-%m-%dT%H:%M:%S,%N%:z" },
    });
    assert(table.has("date"));
    return table.get(spec);
}

fn rfc3339(spec: Bytes) ?Bytes {
    assert(spec.len <= max_len);
    assert(spec.len < max_len);
    if (eql(spec, "date")) return "%Y-%m-%d";
    if (eql(spec, "seconds")) return "%Y-%m-%d %H:%M:%S%:z";
    if (eql(spec, "ns")) return "%Y-%m-%d %H:%M:%S.%N%:z";
    return null;
}

const Preset = struct { fmt: ?Bytes, option: Bytes, spec: Bytes };

/// The format `-I`, `--iso-8601`, `--rfc-3339` or `-R` stands for, or null for another option.
fn presetFor(arg: Bytes) ?Preset {
    assert(arg.len <= max_len);
    if (std.mem.startsWith(u8, arg, "-I") or std.mem.startsWith(u8, arg, "--iso-8601")) {
        const spec = if (arg[1] == 'I') arg[2..] else if (arg.len > 11) arg[11..] else "";
        return .{ .fmt = iso(spec), .option = "--iso-8601", .spec = spec };
    }
    if (std.mem.startsWith(u8, arg, "--rfc-3339=")) {
        return .{ .fmt = rfc3339(arg[11..]), .option = "--rfc-3339", .spec = arg[11..] };
    }
    const email = eql(arg, "-R") or eql(arg, "--rfc-email") or eql(arg, "--rfc-2822");
    if (email) return .{ .fmt = "%a, %d %b %Y %H:%M:%S %z", .option = arg, .spec = "" };
    assert(!email);
    return null;
}

/// Reports a second format, as `+FORMAT` with `-I`, `-R` or `--rfc-3339`.
fn multipleFormats(sh: *Shell) u8 {
    assert(sh.frames.items.len <= interp.max_frames);
    sh.write(2, "date: multiple output formats specified\n") catch {};
    assert(sh.frames.items.len <= interp.max_frames);
    return 1;
}

/// Reads the options. Returns a status when they are invalid.
fn options(sh: *Shell, argv: []const Bytes, o: *Options) ?u8 {
    assert(argv.len > 0);
    assert(o.format == null);
    var i: u32 = 1;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        const next = if (i + 1 < argv.len) argv[i + 1] else null;
        if (arg.len > 1 and arg[0] == '+') {
            if (o.preset != null) return multipleFormats(sh);
            if (o.format != null) o.extra = o.extra orelse arg else o.format = arg[1..];
        } else if (eql(arg, "-u") or eql(arg, "--utc") or eql(arg, "--universal")) {
            o.utc = true;
        } else if (eql(arg, "-d") or eql(arg, "--date") or eql(arg, "-r") or eql(
            arg,
            "--reference",
        )) {
            const value = next orelse return usageError(
                sh,
                "option requires an argument -- '{c}'",
                .{arg[arg.len - 1]},
            );
            const is_date = eql(arg, "-d") or eql(arg, "--date");
            if (is_date) o.date = value else o.reference = value;
            i += 1;
        } else if (std.mem.startsWith(u8, arg, "--date=")) {
            o.date = arg[7..];
        } else if (std.mem.startsWith(u8, arg, "--reference=")) {
            o.reference = arg[12..];
        } else if (std.mem.startsWith(u8, arg, "-d") or std.mem.startsWith(u8, arg, "-r")) {
            if (arg[1] == 'd') o.date = arg[2..] else o.reference = arg[2..];
        } else if (presetFor(arg)) |p| {
            if (o.preset != null or o.format != null) return multipleFormats(sh);
            o.preset = p.fmt orelse return usageError(
                sh,
                "invalid argument ‘{s}’ for ‘{s}’",
                .{ p.spec, p.option },
            );
        } else if (eql(arg, "-j")) {
            o.no_set = true;
        } else if (eql(arg, "-f") or eql(arg, "-v")) {
            const value = next orelse return usageError(
                sh,
                "option requires an argument -- '{c}'",
                .{arg[1]},
            );
            i += 1;
            if (arg[1] == 'f') o.input = value else if (o.adjusts < max_adjust) {
                o.adjust[o.adjusts] = value;
                o.adjusts += 1;
            }
        } else if (std.mem.startsWith(u8, arg, "-v")) {
            if (o.adjusts < max_adjust) {
                o.adjust[o.adjusts] = arg[2..];
                o.adjusts += 1;
            }
        } else if (arg.len > 1 and arg[0] == '-') {
            return usageError(sh, "invalid option -- '{c}'", .{arg[1]});
        } else o.extra = o.extra orelse arg;
    }
    if (o.date != null and o.reference != null) {
        return usageError(
            sh,
            "the options to specify dates for printing are mutually exclusive",
            .{},
        );
    }
    if (o.extra != null and o.no_set) return null;
    if (o.extra) |e| return usageError(sh, "extra operand ‘{s}’", .{e});
    return null;
}

/// The `date` utility.
pub fn date(sh: *Shell, argv: []const Bytes) Error!u8 {
    assert(argv.len > 0);
    var o: Options = .{};
    if (options(sh, argv, &o)) |status| return status;
    const a = sh.alloc();
    const z = if (o.utc) Zone{} else zone(sh.scalar("TZ") orelse "UTC");
    const now = sh.clockNow();
    var t = @divFloor(now, ns_per_s);
    var ns = @mod(now, ns_per_s);
    if (o.reference) |path| {
        if (sh.stat(a, path)) |st| {
            t = @divFloor(st.meta.mtime, ns_per_s);
            ns = @mod(st.meta.mtime, ns_per_s);
        } else if (allDigits(path)) {
            // BSD reads digits that name no file as seconds since the epoch.
            t = inRange(std.fmt.parseInt(i64, path, 10) catch 0) orelse 0;
            ns = 0;
        } else {
            try sh.print(2, "date: {s}: No such file or directory\n", .{path});
            return 1;
        }
    }
    if (o.no_set) if (o.extra) |operand| {
        const parsed = if (o.input) |fmt| strptime(
            fmt,
            operand,
            t,
            z,
        ) else bsdOperand(operand, t, z);
        t = parsed orelse {
            if (o.input) |fmt| {
                try sh.print(
                    2,
                    "Failed conversion of ``{s}'' using format ``{s}''\n",
                    .{ operand, fmt },
                );
            }
            try sh.write(2, bsd_usage);
            return 1;
        };
        ns = 0;
    };
    for (o.adjust[0..o.adjusts]) |adj| {
        t = adjust(adj, t, z) orelse {
            try sh.print(2, "date: {s}: illegal time adjustment\n", .{adj});
            return 1;
        };
    }
    if (o.date) |text_| {
        var p: Parsed = .{};
        const found = if (try parseString(a, text_, &p)) resolve(p, t, z) else null;
        t = found orelse {
            try sh.print(2, "date: invalid date ‘{s}’\n", .{text_});
            return 1;
        };
        ns = if (p.epoch != null or p.hour != null or p.year != null or p.day != null) p.ns else ns;
    }
    const l = local(z, t);
    var out: std.ArrayList(u8) = .empty;
    const fmt = o.format orelse o.preset orelse "%a %b %e %H:%M:%S %Z %Y";
    try format(a, &out, fmt, .{ .t = t, .ns = ns, .off = l.off, .name = l.name });
    try out.append(a, '\n');
    try sh.write(1, out.items);
    assert(out.items.len > 0);
    return 0;
}

const bsd_usage =
    \\date: illegal time format
    \\usage: date [-jnRu] [-I[date|hours|minutes|seconds|ns]] [-f input_fmt]
    \\            [ -z output_zone ] [-r filename|seconds] [-v[+|-]val[y|m|w|d|H|M|S]]
    \\            [[[[mm]dd]HH]MM[[cc]yy][.SS] | new_date] [+output_fmt]
    \\
;

/// The local fields of an instant and the instant they name back, for BSD's edits.
const Fields = struct { year: i64, month: i64, day: i64, hour: i64, minute: i64, second: i64 };

fn fields(t: i64, z: Zone) Fields {
    assert(z.std_name.len > 0);
    const c = clock.civil(t + local(z, t).off);
    assert(c.month >= 1);
    return .{
        .year = c.year,
        .month = c.month,
        .day = c.day,
        .hour = c.hour,
        .minute = c.minute,
        .second = c.second,
    };
}

/// The instant the local fields `f` name, or null when it is out of range.
fn instant(f: Fields, z: Zone) ?i64 {
    assert(z.std_name.len > 0);
    return inRange(fromLocal(z, wallOf(f) orelse return null));
}

fn monthDays(year: i64, month: i64) i64 {
    assert(month >= 1);
    assert(month <= 12);
    return daysFrom(year, month + 1, 1) - daysFrom(year, month, 1);
}

/// Applies BSD's `-v [+|-]N[ymwdHMS]`: a sign adds, no sign sets the field.
fn adjust(spec: Bytes, t: i64, z: Zone) ?i64 {
    assert(spec.len <= max_len);
    assert(z.std_name.len > 0);
    if (spec.len < 2) return null;
    const sign: i64 = if (spec[0] == '-') -1 else if (spec[0] == '+') 1 else 0;
    const digits = spec[@intFromBool(sign != 0) .. spec.len - 1];
    const n = std.fmt.parseInt(i64, digits, 10) catch return null;
    if (@abs(n) > max_field) return null;
    var f = fields(t, z);
    const unit = spec[spec.len - 1];
    if (sign == 0) {
        switch (unit) {
            'y' => f.year = if (n < 100) 2000 + n else n,
            'm' => f.month = n,
            'd' => f.day = n,
            'H' => f.hour = n,
            'M' => f.minute = n,
            'S' => f.second = n,
            else => return null,
        }
        return instant(f, z);
    }
    switch (unit) {
        'y', 'm' => {
            const months = f.year * 12 + f.month - 1 + sign * n * @as(
                i64,
                if (unit == 'y') 12 else 1,
            );
            f.year = @divFloor(months, 12);
            assert(@abs(f.year) <= 2 * max_field);
            if (@abs(f.year) > max_field - 1) return null;
            f.month = @mod(months, 12) + 1;
            f.day = @min(f.day, monthDays(f.year, f.month));
            return instant(f, z);
        },
        'w', 'd' => f.day += sign * n * @as(i64, if (unit == 'w') 7 else 1),
        'H' => return inRange(t + sign * n * 3600),
        'M' => return inRange(t + sign * n * 60),
        'S' => return inRange(t + sign * n),
        else => return null,
    }
    return instant(f, z);
}

/// Reads BSD's `[[[mm]dd]HH]MM[[cc]yy][.ss]` operand over the current time.
fn bsdOperand(text_: Bytes, t: i64, z: Zone) ?i64 {
    assert(text_.len <= max_len);
    assert(z.std_name.len > 0);
    var f = fields(t, z);
    const dot = std.mem.indexOfScalar(u8, text_, '.');
    const main = text_[0 .. dot orelse text_.len];
    if (!allDigits(main) or main.len % 2 != 0 or main.len < 2) return null;
    if (dot) |d| f.second = std.fmt.parseInt(
        i64,
        text_[d + 1 ..],
        10,
    ) catch return null else f.second = 0;
    const two = struct {
        fn at(s: Bytes, k: usize) i64 {
            assert(k + 2 <= s.len);
            assert(std.ascii.isDigit(s[k]));
            return (s[k] - '0') * 10 + (s[k + 1] - '0');
        }
    }.at;
    const n = main.len;
    if (n >= 8) {
        f.month = two(main, 0);
        f.day = two(main, 2);
        f.hour = two(main, 4);
        f.minute = two(main, 6);
        if (n == 10) f.year = 2000 + two(main, 8);
        if (n == 12) f.year = two(main, 8) * 100 + two(main, 10);
    } else {
        f.minute = two(main, n - 2);
        if (n >= 4) f.hour = two(main, n - 4);
        if (n >= 6) f.day = two(main, n - 6);
    }
    return instant(f, z);
}

/// Reads `text_` with a `strptime` format, as BSD's `-f` does, over the current time.
fn strptime(fmt: Bytes, text_: Bytes, t: i64, z: Zone) ?i64 {
    assert(fmt.len <= max_len);
    var f = fields(t, z);
    var i: u32 = 0;
    var k: u32 = 0;
    while (i < fmt.len) : (i += 1) {
        if (fmt[i] != '%' or i + 1 >= fmt.len) {
            if (k >= text_.len or text_[k] != fmt[i]) return null;
            k += 1;
            continue;
        }
        i += 1;
        const c = fmt[i];
        if (c == 'b' or c == 'B' or c == 'h') {
            const m = monthOf(text_[k..@min(k + 3, text_.len)]) orelse return null;
            f.month = m;
            k += 3;
            while (k < text_.len and std.ascii.isAlphabetic(text_[k])) k += 1;
            continue;
        }
        const start = k;
        const widest: u32 = if (c == 'Y' or c == 's') 20 else 2;
        while (k < text_.len and std.ascii.isDigit(text_[k]) and k - start < widest) k += 1;
        const v = std.fmt.parseInt(i64, text_[start..k], 10) catch return null;
        switch (c) {
            'Y' => f.year = v,
            'y' => f.year = if (v < 69) 2000 + v else 1900 + v,
            'm' => if (v < 1 or v > 12) return null else {
                f.month = v;
            },
            'd', 'e' => if (v < 1 or v > 31) return null else {
                f.day = v;
            },
            'H' => f.hour = v,
            'M' => f.minute = v,
            'S' => f.second = v,
            's' => return inRange(v),
            else => return null,
        }
    }
    if (k != text_.len) return null;
    assert(i >= fmt.len);
    return instant(f, z);
}
