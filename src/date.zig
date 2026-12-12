//! Date arithmetic and formatting on time values, pure: MakeTime, MakeDay, MakeDate, and
//! TimeClip (ECMA-262 21.4.1.27 to 21.4.1.31), the field split of 21.4.1.3 to 21.4.1.14, the
//! string forms of Date.prototype.toString, toDateString, toTimeString, toUTCString, and
//! toISOString (21.4.4.35 to 21.4.4.43), and Date.parse (21.4.3.2). A time value is an `f64` of
//! milliseconds since the epoch, and NaN is an invalid date.
//!
//! The engine treats local time as UTC, since a cell has no time zone, so toString prints
//! `GMT+0000` and a date-time without an offset parses as UTC.
//!
//! The oracle is quickjs-ng at `a71d444b` (`vendor/quickjs-ng/quickjs.c`): `get_date_fields`,
//! `set_date_fields`, `get_date_string`, and `js_Date_parse` with its ISO and fallback parsers,
//! which this file mirrors, including the 127-character limit on a parsed string. It differs in
//! three ways. Local time is UTC, where quickjs-ng reads the host's zone. makeTime rejects a
//! year beyond one million or a month beyond ten million, as V8's `MakeDay` does, where
//! quickjs-ng bounds the year after months fold into it. parse applies TimeClip after it
//! subtracts the zone offset, as the spec and V8 do, where quickjs-ng clips first and can return
//! a time value outside the range.

const std = @import("std");
const number = @import("number.zig");
const assert = std.debug.assert;

/// A string as the engine stores it: Latin-1 bytes or UTF-16 code units.
pub const Input = number.Input;

const ms_per_day: i64 = 86_400_000;
const max_time: f64 = 8.64e15;
const month_days = [12]u8{ 31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 };
const month_names = "JanFebMarAprMayJunJulAugSepOctNovDec";
const day_names = "SunMonTueWedThuFriSat";

/// The calendar fields of a time value in UTC.
pub const Parts = struct {
    /// The proleptic Gregorian year, with year 0 before year 1.
    year: i32,
    /// The month from 0 for January to 11 for December.
    month: u8,
    /// The day of the month from 1 to 31.
    day: u8,
    /// The day of the week from 0 for Sunday to 6 for Saturday.
    weekday: u8,
    /// The hour from 0 to 23.
    hour: u8,
    /// The minute from 0 to 59.
    minute: u8,
    /// The second from 0 to 59.
    second: u8,
    /// The millisecond from 0 to 999.
    ms: u16,
};

fn daysFromYear(y: i64) i64 {
    assert(y > -20_000_000);
    assert(y < 20_000_000);
    return 365 * (y - 1970) + @divFloor(y - 1969, 4) - @divFloor(y - 1901, 100) +
        @divFloor(y - 1601, 400);
}

fn daysInYear(y: i64) i64 {
    const leap = @mod(y, 4) == 0 and (@mod(y, 100) != 0 or @mod(y, 400) == 0);
    const days: i64 = if (leap) 366 else 365;
    assert(days >= 365);
    assert(days <= 366);
    return days;
}

/// Days from the start of year `y` to the first of month `month`.
fn daysBeforeMonth(y: i64, month: u32) i64 {
    assert(month < 12);
    var days: i64 = 0;
    var i: u32 = 0;
    while (i < month) : (i += 1) {
        days += month_days[i];
        if (i == 1) days += daysInYear(y) - 365;
    }
    assert(days >= 0);
    return days;
}

/// Returns the TimeClip (21.4.1.31) of `t`: NaN beyond 8.64e15 ms, else its integer part, with
/// -0 read as +0.
fn timeClip(t: f64) f64 {
    if (!std.math.isFinite(t)) return std.math.nan(f64);
    if (@abs(t) > max_time) return std.math.nan(f64);
    assert(!std.math.isNan(t));
    const v = @trunc(t) + 0.0;
    assert(@abs(v) <= max_time);
    return v;
}

/// Returns TimeClip(MakeDate(MakeDay(year, month, day), MakeTime(h, m, s, ms))). Each argument
/// counts by its integer part, and any non-finite argument gives NaN.
pub fn makeTime(year: f64, month: f64, day: f64, h: f64, m: f64, s: f64, ms: f64) f64 {
    const all = [7]f64{ year, month, day, h, m, s, ms };
    const tv = makeDate(all);
    if (!std.math.isNan(tv)) assert(std.math.isFinite(year));
    const clipped = timeClip(tv);
    if (!std.math.isNan(clipped)) assert(clipped == @trunc(clipped));
    return clipped;
}

/// Returns MakeDate(MakeDay(f[0], f[1], f[2]), MakeTime(f[3], f[4], f[5], f[6])) before
/// TimeClip, or NaN.
fn makeDate(f: [7]f64) f64 {
    for (f) |v| {
        if (!std.math.isFinite(v)) return std.math.nan(f64);
    }
    const y = @trunc(f[0]);
    const mo = @trunc(f[1]);
    if (y < -1_000_000 or y > 1_000_000) return std.math.nan(f64);
    if (mo < -10_000_000 or mo > 10_000_000) return std.math.nan(f64);
    const ym: i64 = @as(i64, @intFromFloat(y)) + @as(i64, @intFromFloat(@floor(mo / 12)));
    const mn: u32 = @intFromFloat(@mod(mo, 12));
    assert(mn < 12);
    const days = daysFromYear(ym) + daysBeforeMonth(ym, mn);
    const date_day = @as(f64, @floatFromInt(days)) + @trunc(f[2]) - 1;
    var time = @trunc(f[3]) * 3_600_000;
    time += @trunc(f[4]) * 60_000;
    time += @trunc(f[5]) * 1000;
    time += @trunc(f[6]);
    const tv = date_day * 86_400_000 + time;
    assert(!std.math.isNan(date_day));
    return tv;
}

/// Returns the year of day `days` since the epoch and stores the day within that year.
fn yearFromDays(days: *i64) i64 {
    const d = days.*;
    assert(d > -400_000_000);
    assert(d < 400_000_000);
    var y = @divFloor(d * 10_000, 3_652_425) + 1970;
    var round: u32 = 0;
    while (round < 8) : (round += 1) {
        var d1 = d - daysFromYear(y);
        if (d1 < 0) {
            y -= 1;
            d1 += daysInYear(y);
            if (d1 >= 0) {
                days.* = d1;
                return y;
            }
            continue;
        }
        const nd = daysInYear(y);
        if (d1 < nd) {
            days.* = d1;
            return y;
        }
        y += 1;
    }
    unreachable;
}

/// Returns the UTC calendar fields of the finite time value `t`.
pub fn parts(t: f64) Parts {
    assert(std.math.isFinite(t));
    assert(@abs(t) <= max_time);
    const d: i64 = @intFromFloat(@trunc(t));
    var rest = @mod(d, ms_per_day);
    var days = @divExact(d - rest, ms_per_day);
    const ms = @mod(rest, 1000);
    rest = @divExact(rest - ms, 1000);
    const weekday = @mod(days + 4, 7);
    const y = yearFromDays(&days);
    var month: u32 = 0;
    while (month < 11) : (month += 1) {
        var md: i64 = month_days[month];
        if (month == 1) md += daysInYear(y) - 365;
        if (days < md) break;
        days -= md;
    }
    assert(days < 31);
    return .{
        .year = @intCast(y),
        .month = @intCast(month),
        .day = @intCast(days + 1),
        .weekday = @intCast(weekday),
        .hour = @intCast(@divFloor(rest, 3600)),
        .minute = @intCast(@mod(@divFloor(rest, 60), 60)),
        .second = @intCast(@mod(rest, 60)),
        .ms = @intCast(ms),
    };
}

/// Appends ASCII text to a fixed buffer.
const Writer = struct {
    buf: []u8,
    pos: u32 = 0,

    fn text(w: *Writer, s: []const u8) void {
        assert(w.pos + s.len <= w.buf.len);
        assert(s.len > 0);
        @memcpy(w.buf[w.pos..][0..s.len], s);
        w.pos += @intCast(s.len);
    }

    /// Writes `v` in decimal, padded with zeros to `width` digits.
    fn int(w: *Writer, v: u32, width: u8) void {
        assert(width <= 10);
        var tmp: [10]u8 = undefined;
        var n: u8 = 0;
        var rest = v;
        while (n < width or rest != 0) : (n += 1) {
            tmp[9 - n] = @intCast('0' + rest % 10);
            rest /= 10;
        }
        assert(n <= 10);
        w.text(tmp[10 - n ..]);
    }

    /// Writes a year as C's `%0*d` with width `4 + (y < 0)`: a minus sign and at least four
    /// digits.
    fn year(w: *Writer, y: i32) void {
        assert(y > -1_000_000_000);
        if (y < 0) w.text("-");
        w.int(@abs(y), 4);
        assert(w.pos <= w.buf.len);
    }

    fn time(w: *Writer, p: Parts) void {
        assert(p.hour < 24);
        assert(p.minute < 60);
        w.int(p.hour, 2);
        w.text(":");
        w.int(p.minute, 2);
        w.text(":");
        w.int(p.second, 2);
    }

    fn done(w: *const Writer) []const u8 {
        assert(w.pos > 0);
        assert(w.pos <= w.buf.len);
        return w.buf[0..w.pos];
    }
};

fn dayName(p: Parts) []const u8 {
    assert(p.weekday < 7);
    const i: u32 = p.weekday;
    assert(i * 3 + 3 <= day_names.len);
    return day_names[i * 3 ..][0..3];
}

fn monthName(p: Parts) []const u8 {
    assert(p.month < 12);
    const i: u32 = p.month;
    assert(i * 3 + 3 <= month_names.len);
    return month_names[i * 3 ..][0..3];
}

/// Date.prototype.toISOString for a finite time value: "2026-12-07T19:00:50.576Z", with years
/// outside 0 to 9999 as +YYYYYY or -YYYYYY.
pub fn toISOString(t: f64, buf: *[32]u8) []const u8 {
    assert(std.math.isFinite(t));
    const p = parts(t);
    var w: Writer = .{ .buf = buf };
    if (p.year >= 0 and p.year <= 9999) {
        w.int(@intCast(p.year), 4);
    } else {
        w.text(if (p.year < 0) "-" else "+");
        w.int(@abs(p.year), 6);
    }
    w.text("-");
    w.int(p.month + 1, 2);
    w.text("-");
    w.int(p.day, 2);
    w.text("T");
    w.time(p);
    w.text(".");
    w.int(p.ms, 3);
    w.text("Z");
    assert(w.pos >= 24);
    return w.done();
}

fn writeDate(w: *Writer, p: Parts) void {
    assert(p.day >= 1);
    assert(p.day <= 31);
    w.text(dayName(p));
    w.text(" ");
    w.text(monthName(p));
    w.text(" ");
    w.int(p.day, 2);
    w.text(" ");
    w.year(p.year);
}

/// Date.prototype.toString as quickjs-ng prints it with UTC as local time:
/// "Mon Dec 07 2026 19:00:50 GMT+0000", or "Invalid Date" for NaN.
pub fn toString(t: f64, buf: *[64]u8) []const u8 {
    var w: Writer = .{ .buf = buf };
    if (std.math.isNan(t)) {
        w.text("Invalid Date");
        return w.done();
    }
    const p = parts(t);
    writeDate(&w, p);
    assert(w.pos >= 15);
    w.text(" ");
    w.time(p);
    w.text(" GMT+0000");
    assert(w.pos >= 33);
    return w.done();
}

/// Date.prototype.toDateString as quickjs-ng prints it: "Mon Dec 07 2026", or "Invalid Date".
pub fn toDateString(t: f64, buf: *[64]u8) []const u8 {
    var w: Writer = .{ .buf = buf };
    if (std.math.isNan(t)) {
        w.text("Invalid Date");
        return w.done();
    }
    writeDate(&w, parts(t));
    assert(w.pos >= 15);
    assert(w.pos <= 21);
    return w.done();
}

/// Date.prototype.toTimeString as quickjs-ng prints it with UTC as local time:
/// "19:00:50 GMT+0000", or "Invalid Date".
pub fn toTimeString(t: f64, buf: *[64]u8) []const u8 {
    var w: Writer = .{ .buf = buf };
    if (std.math.isNan(t)) {
        w.text("Invalid Date");
        return w.done();
    }
    w.time(parts(t));
    assert(w.pos == 8);
    w.text(" GMT+0000");
    assert(w.pos == 17);
    return w.done();
}

/// Date.prototype.toUTCString as quickjs-ng prints it: "Mon, 07 Dec 2026 19:00:50 GMT", or
/// "Invalid Date".
pub fn toUTCString(t: f64, buf: *[64]u8) []const u8 {
    var w: Writer = .{ .buf = buf };
    if (std.math.isNan(t)) {
        w.text("Invalid Date");
        return w.done();
    }
    const p = parts(t);
    w.text(dayName(p));
    w.text(", ");
    w.int(p.day, 2);
    w.text(" ");
    w.text(monthName(p));
    w.text(" ");
    w.year(p.year);
    w.text(" ");
    w.time(p);
    assert(w.pos >= 25);
    w.text(" GMT");
    assert(w.pos >= 29);
    return w.done();
}

/// The bytes quickjs-ng's `js_Date_parse` reads: at most 127 characters, then NUL padding, so a
/// read past the text sees zeros.
const parse_len = 127;
const Text = [parse_len + 9]u8;

/// The fields a parse fills: year, month, day, hour, minute, second, millisecond, an unused
/// slot, and the zone offset in minutes east of UTC.
const Fields = [9]i32;

/// A read position in `Text`.
const Cursor = struct {
    s: *const Text,
    p: u32,

    fn at(c: *const Cursor, i: u32) u8 {
        assert(i < c.s.len);
        assert(c.p <= parse_len + 1);
        return c.s[i];
    }

    fn peek(c: *const Cursor) u8 {
        assert(c.p <= parse_len);
        assert(c.s[parse_len] == 0);
        return c.at(c.p);
    }

    fn skipChar(c: *Cursor, ch: u8) bool {
        assert(ch != 0);
        if (c.peek() != ch) return false;
        c.p += 1;
        assert(c.p <= parse_len);
        return true;
    }

    /// Mirrors `string_get_digits`: at least `min` digits, at most `max` unless it is 0, and
    /// fewer than ten.
    fn digits(c: *Cursor, min: u32, max: u32) ?i32 {
        assert(min <= 6);
        assert(max <= 6);
        var v: i32 = 0;
        var p = c.p;
        while (c.at(p) >= '0' and c.at(p) <= '9') {
            if (v >= 100_000_000) return null;
            v = v * 10 + (c.at(p) - '0');
            p += 1;
            if (p - c.p == max) break;
        }
        if (p - c.p < min) return null;
        c.p = p;
        return v;
    }

    /// Mirrors `string_get_milliseconds`: an optional fraction, truncated to milliseconds.
    fn milliseconds(c: *Cursor, out: *i32) void {
        const sep = c.peek();
        assert(c.p <= parse_len);
        if (sep != '.' and sep != ',') return;
        var p = c.p + 1;
        const start = p;
        var mul: i32 = 100;
        var ms: i32 = 0;
        while (c.at(p) >= '0' and c.at(p) <= '9') {
            ms += (c.at(p) - '0') * mul;
            mul = @divTrunc(mul, 10);
            p += 1;
            if (p - start == 9) break;
        }
        assert(ms < 1000);
        if (p == start) return;
        out.* = ms;
        c.p = p;
    }

    /// Mirrors `string_get_tzoffset`: Z, or a sign and an offset in hours and minutes.
    fn tzOffset(c: *Cursor, strict: bool) ?i32 {
        assert(c.p <= parse_len);
        var probe: Cursor = .{ .s = c.s, .p = c.p + 1 };
        const sign = c.peek();
        if (sign == 'Z') {
            c.p += 1;
            return 0;
        }
        if (sign != '+' and sign != '-') return null;
        const first = probe.p;
        var hh = probe.digits(1, 0) orelse return null;
        var n = probe.p - first;
        if (strict and n != 2 and n != 4) return null;
        while (n > 4) : (n -= 2) hh = @divTrunc(hh, 100);
        var mm: i32 = 0;
        if (n > 2) {
            mm = @mod(hh, 100);
            hh = @divTrunc(hh, 100);
        } else if (probe.skipChar(':')) {
            mm = probe.digits(2, 2) orelse return null;
        }
        if (hh > 23 or mm > 59) return null;
        assert(hh >= 0);
        c.p = probe.p;
        const tz = hh * 60 + mm;
        return if (sign == '+') tz else -tz;
    }

    /// Mirrors `string_match`: a case-insensitive ASCII word.
    fn match(c: *Cursor, word: []const u8) bool {
        assert(word.len > 0);
        assert(word.len <= 4);
        for (word, 0..) |ch, i| {
            if (std.ascii.toUpper(c.at(c.p + @as(u32, @intCast(i)))) != ch) return false;
        }
        c.p += @intCast(word.len);
        return true;
    }

    /// Mirrors `string_get_month`: a month abbreviation, returned from 1 to 12.
    fn month(c: *Cursor) ?i32 {
        assert(month_names.len == 36);
        var n: u32 = 0;
        while (n < 12) : (n += 1) {
            var i: u32 = 0;
            while (i < 3) : (i += 1) {
                const want = std.ascii.toUpper(month_names[n * 3 + i]);
                if (std.ascii.toUpper(c.at(c.p + i)) != want) break;
            }
            if (i == 3) {
                c.p += 3;
                return @intCast(n + 1);
            }
        }
        assert(n == 12);
        return null;
    }

    /// Mirrors `string_skip_until`: stops at NUL or at a byte of `stop`.
    fn skipUntil(c: *Cursor, stop: []const u8) void {
        assert(stop.len > 0);
        while (c.peek() != 0 and std.mem.indexOfScalar(u8, stop, c.peek()) == null) c.p += 1;
        assert(c.p <= parse_len);
    }
};

/// Mirrors `js_date_parse_isostring`. A malformed time sets the hour to 100, which the range
/// check rejects, as quickjs-ng does.
fn parseIso(s: *const Text, f: *Fields, local: *bool) bool {
    assert(s[parse_len] == 0);
    var c: Cursor = .{ .s = s, .p = 0 };
    f.* = .{ 0, 0, 1, 0, 0, 0, 0, 0, 0 };
    local.* = false;
    const sign = c.peek();
    if (sign == '-' or sign == '+') {
        c.p += 1;
        f[0] = c.digits(6, 6) orelse return false;
        if (sign == '-') {
            if (f[0] == 0) return false;
            f[0] = -f[0];
        }
    } else {
        f[0] = c.digits(4, 4) orelse return false;
    }
    if (c.skipChar('-')) {
        f[1] = c.digits(2, 2) orelse return false;
        if (f[1] < 1) return false;
        f[1] -= 1;
        if (c.skipChar('-')) {
            f[2] = c.digits(2, 2) orelse return false;
            if (f[2] < 1) return false;
        }
    }
    if (c.skipChar('T')) {
        local.* = true;
        const hour = c.digits(2, 2);
        const colon = hour != null and c.skipChar(':');
        const minute = if (colon) c.digits(2, 2) else null;
        if (minute == null) {
            f[3] = 100;
            return true;
        }
        f[3] = hour.?;
        f[4] = minute.?;
        if (c.skipChar(':')) {
            f[5] = c.digits(2, 2) orelse return false;
            c.milliseconds(&f[6]);
        }
    }
    if (c.peek() != 0) {
        local.* = false;
        f[8] = c.tzOffset(true) orelse return false;
    }
    assert(f[1] >= 0);
    return c.peek() == 0;
}

/// The zone abbreviations quickjs-ng's `js_tzabbr` accepts, in its order, with offsets in
/// minutes east of UTC.
const Abbr = struct { name: []const u8, offset: i32 };
const zone_abbrs = [_]Abbr{
    .{ .name = "GMT", .offset = 0 },       .{ .name = "UTC", .offset = 0 },
    .{ .name = "UT", .offset = 0 },        .{ .name = "Z", .offset = 0 },
    .{ .name = "EDT", .offset = -4 * 60 }, .{ .name = "EST", .offset = -5 * 60 },
    .{ .name = "CDT", .offset = -5 * 60 }, .{ .name = "CST", .offset = -6 * 60 },
    .{ .name = "MDT", .offset = -6 * 60 }, .{ .name = "MST", .offset = -7 * 60 },
    .{ .name = "PDT", .offset = -7 * 60 }, .{ .name = "PST", .offset = -8 * 60 },
    .{ .name = "WET", .offset = 0 },       .{ .name = "WEST", .offset = 1 * 60 },
    .{ .name = "CET", .offset = 1 * 60 },  .{ .name = "CEST", .offset = 2 * 60 },
    .{ .name = "EET", .offset = 2 * 60 },  .{ .name = "EEST", .offset = 3 * 60 },
};

/// The state of `js_date_parse_otherstring` across its words.
const Other = struct {
    c: Cursor,
    f: *Fields,
    local: *bool,
    num: [3]i32 = .{ 0, 0, 0 },
    num_index: u32 = 0,
    has_year: bool = false,
    has_mon: bool = false,
    has_time: bool = false,

    fn twoDigitYear(v: i32) i32 {
        assert(v >= 0);
        var y = v;
        if (v < 100) y += 1900;
        if (v < 50) y += 100;
        assert(y >= v);
        return y;
    }

    /// Reads a word that starts with a sign: a zone offset after a time, or a signed year.
    fn signed(o: *Other) bool {
        const sign = o.c.peek();
        assert(sign != 0);
        assert(sign != ' ');
        if (o.has_time) {
            if (o.c.tzOffset(false)) |tz| {
                o.f[8] = tz;
                o.local.* = false;
                return true;
            }
        }
        o.c.p += 1;
        const val = o.c.digits(1, 0) orelse return true;
        if (sign == '-' and val == 0) return false;
        o.f[0] = if (sign == '-') -val else val;
        o.has_year = true;
        return true;
    }

    /// Reads a word that starts with a digit: a time, a year, or a day or month number.
    fn numeric(o: *Other, start: u32, val: i32) bool {
        assert(val >= 0);
        assert(o.c.p > start);
        if (o.c.skipChar(':')) {
            o.f[3] = val;
            o.f[4] = o.c.digits(1, 2) orelse return false;
            if (o.c.skipChar(':')) {
                o.f[5] = o.c.digits(1, 2) orelse return false;
                o.c.milliseconds(&o.f[6]);
            } else if (o.c.peek() != 0 and o.c.peek() != ' ') {
                return false;
            }
            o.has_time = true;
        } else if (o.c.p - start > 2) {
            o.f[0] = val;
            o.has_year = true;
        } else if (val < 1 or val > 31) {
            o.f[0] = twoDigitYear(val);
            o.has_year = true;
        } else {
            if (o.num_index == 3) return false;
            o.num[o.num_index] = val;
            o.num_index += 1;
        }
        return true;
    }

    /// Skips a parenthesized phrase, with nesting.
    fn paren(o: *Other) bool {
        assert(o.c.peek() == '(');
        var level: i32 = 0;
        while (o.c.peek() != 0) {
            const ch = o.c.peek();
            o.c.p += 1;
            if (ch == '(') level += 1;
            if (ch == ')') level -= 1;
            if (level == 0) break;
        }
        assert(level >= 0);
        return level == 0;
    }

    /// Reads one word and reports whether the parse goes on. `skip` reports whether the
    /// separators after the word are skipped, which quickjs-ng omits after AM, PM, and a zone.
    fn word(o: *Other, skip: *bool) bool {
        const start = o.c.p;
        const ch = o.c.peek();
        assert(ch != 0);
        skip.* = true;
        if (ch == '+' or ch == '-') return o.signed();
        if (o.c.digits(1, 0)) |val| return o.numeric(start, val);
        if (o.c.month()) |m| {
            o.f[1] = m;
            o.has_mon = true;
            o.c.skipUntil("0123456789 -/(");
            return true;
        }
        skip.* = false;
        if (o.has_time and o.c.match("PM")) {
            if (o.f[3] != 12) o.f[3] += 12;
            return true;
        }
        if (o.has_time and o.c.match("AM")) {
            if (o.f[3] > 12) return false;
            if (o.f[3] == 12) o.f[3] = 0;
            return true;
        }
        for (zone_abbrs) |abbr| {
            if (o.c.match(abbr.name)) {
                o.f[8] = abbr.offset;
                o.local.* = false;
                return true;
            }
        }
        skip.* = true;
        if (ch == '(') return o.paren();
        if (ch == ')') return false;
        if (o.has_year or o.has_mon or o.has_time or o.num_index > 0) return false;
        o.c.skipUntil(" -/(");
        assert(o.c.p >= start);
        return true;
    }

    /// Assigns the collected numbers to year, month, and day, as the switch at the end of
    /// `js_date_parse_otherstring` does.
    fn finish(o: *Other) bool {
        const count = o.num_index + @intFromBool(o.has_year) + @intFromBool(o.has_mon);
        if (count > 3) return false;
        const num = o.num;
        switch (o.num_index) {
            0 => if (!o.has_year) return false,
            1 => if (o.has_mon) {
                o.f[2] = num[0];
            } else {
                o.f[1] = num[0];
            },
            2 => if (!o.has_year and o.has_mon) {
                o.f[0] = twoDigitYear(num[1]);
                o.f[2] = num[0];
            } else {
                o.f[1] = num[0];
                o.f[2] = num[1];
            },
            3 => {
                o.f[0] = twoDigitYear(num[2]);
                o.f[1] = num[0];
                o.f[2] = num[1];
            },
            else => unreachable,
        }
        assert(o.num_index <= 3);
        if (o.f[1] < 1 or o.f[2] < 1) return false;
        o.f[1] -= 1;
        assert(o.f[1] >= 0);
        return true;
    }
};

/// Mirrors `js_date_parse_otherstring`: the toString and toUTCString forms and looser ones.
fn parseOther(s: *const Text, f: *Fields, local: *bool) bool {
    assert(s[parse_len] == 0);
    f.* = .{ 2001, 1, 1, 0, 0, 0, 0, 0, 0 };
    local.* = true;
    var o: Other = .{ .c = .{ .s = s, .p = 0 }, .f = f, .local = local };
    var guard: u32 = 0;
    while (guard <= parse_len) : (guard += 1) {
        while (o.c.peek() == ' ') o.c.p += 1;
        if (o.c.peek() == 0) return o.finish();
        const before = o.c.p;
        var skip = true;
        if (!o.word(&skip)) return false;
        if (skip) {
            while (std.mem.indexOfScalar(u8, "-/.,", o.c.peek()) != null) o.c.p += 1;
        }
        assert(o.c.p > before);
    }
    unreachable;
}

/// Copies the text as `js_Date_parse` does: Unicode spaces other than the line separators read
/// as a space, U+2212 as a minus, and other units above 255 as 'x'.
fn narrowText(text: Input, out: *Text) void {
    assert(out.len == parse_len + 9);
    const n: u32 = switch (text) {
        .narrow => |s| @intCast(@min(s.len, parse_len)),
        .wide => |s| @intCast(@min(s.len, parse_len)),
    };
    @memset(out, 0);
    var i: u32 = 0;
    while (i < n) : (i += 1) {
        const c: u16 = switch (text) {
            .narrow => |s| s[i],
            .wide => |s| s[i],
        };
        out[i] = if (c != 0x2028 and c != 0x2029 and number.isSpace(c))
            ' '
        else if (c == 0x2212)
            '-'
        else if (c > 255)
            'x'
        else
            @intCast(c);
    }
    assert(out[parse_len] == 0);
    assert(i <= parse_len);
}

/// Date.parse: the ISO 8601 forms, where a date alone is UTC and a date-time without an offset
/// is local time, which is UTC here, then the toString and toUTCString forms quickjs-ng
/// accepts. Returns NaN for anything else.
pub fn parse(text: Input) f64 {
    var s: Text = undefined;
    narrowText(text, &s);
    var f: Fields = undefined;
    var local = false;
    if (!parseIso(&s, &f, &local) and !parseOther(&s, &f, &local)) return std.math.nan(f64);
    const field_max = [6]i32{ 0, 11, 31, 24, 59, 59 };
    var i: u32 = 1;
    while (i < 6) : (i += 1) {
        if (f[i] > field_max[i]) return std.math.nan(f64);
    }
    if (f[3] == 24 and (f[4] | f[5] | f[6]) != 0) return std.math.nan(f64);
    var fields: [7]f64 = undefined;
    for (&fields, f[0..7]) |*dst, v| dst.* = @floatFromInt(v);
    const tv = makeDate(fields) - @as(f64, @floatFromInt(f[8])) * 60_000;
    assert(f[8] > -24 * 60);
    assert(f[8] < 24 * 60);
    return timeClip(tv);
}
