//! DateTimeFormat's calendars other than the Gregorian one: their arithmetic, the -u-ca-
//! keyword and calendar option, and the fields their patterns format. A locale file holds its
//! calendars' names and patterns (`datedata.cal`), and `zones.zint` the lunisolar and hijri
//! years every locale shares.
//!
//! Patterns extend the Gregorian ones with r (related Gregorian year), U (cyclic year name)
//! and a mark (U+E001 to U+E004) before a numeric field for the numbering ICU's pattern
//! overrides it with: Hebrew letters, Han digits, Chinese day names, Japanese 元 for an era's
//! first year.
//!
//! Ported from djs's `crates/djs-core/src/builtins/intl/date/calendar.rs` (nanocode 3696f9d0,
//! MIT or Apache-2.0, Copyright Earendil Inc).

const std = @import("std");
const assert = std.debug.assert;
const data = @import("data.zig");
const dd = @import("datedata.zig");
const tz = @import("tz.zig");

const Writer = std.Io.Writer;

/// Calendar identifiers, Gregorian first. The index is a calendar row's id.
pub const names = [_][]const u8{
    "gregory",      "buddhist", "roc",    "japanese", "persian",  "islamic-civil", "islamic-tbla", "islamic-umalqura", "islamic",
    "islamic-rgsa", "hebrew",   "indian", "coptic",   "ethiopic", "ethioaa",       "chinese",      "dangi",            "iso8601",
};

/// The supported calendar a -u-ca- value or calendar option names, after aliases. ECMA-402
/// (Intl era and month code) supports neither "islamic" nor "islamic-rgsa", so both fall back
/// to the locale's calendar, where V8 formats them with ICU's astronomical Hijri calendar.
pub fn canonical(v: []const u8) ?u8 {
    var buf: [32]u8 = undefined;
    if (v.len > buf.len) return null;
    const lower = std.ascii.lowerString(&buf, v);
    if (std.mem.eql(u8, lower, "islamic") or std.mem.eql(u8, lower, "islamic-rgsa")) return null;
    const name = if (std.mem.eql(u8, lower, "islamicc")) "islamic-civil" else if (std.mem.eql(u8, lower, "ethiopic-amete-alem")) "ethioaa" else lower;
    for (names, 0..) |n, i| if (std.mem.eql(u8, n, name)) return @intCast(i);
    return null;
}

/// The calendar a locale formats in without a calendar option or -u-ca- keyword: Thai the
/// Buddhist one and Persian the Persian one.
pub fn defaultFor(locale: []const u8) u8 {
    const end = std.mem.indexOfScalar(u8, locale, '-') orelse locale.len;
    const lang = locale[0..end];
    if (std.mem.eql(u8, lang, "th")) return 1;
    if (std.mem.eql(u8, lang, "fa")) return 4;
    return 0;
}

/// One calendar's names and patterns in a locale file.
pub const Cal = struct {
    file: data.File,
    info: data.Table,
    row: u32,

    fn get(c: Cal, column: u16) u16 {
        return c.info.cell(c.row, column);
    }

    pub fn id(c: Cal) u8 {
        return @intCast(c.get(dd.cal.id));
    }

    fn text(c: Cal, column: u16) []const u8 {
        return c.file.string(c.get(column));
    }

    fn pattern(c: Cal, column: u16) ?[]const u8 {
        return dd.pattern(c.file, c.get(column));
    }

    fn cell(c: Cal, at: u16, k: u32) ?[]const u8 {
        return dd.rowCell(c.file, c.get(at + @as(u16, @intCast(k >> 4))), k & 15);
    }

    /// Name `i` of a list: `at` names the list's first row in the names table.
    fn listName(c: Cal, at: u32, len: u32, i: i64) []const u8 {
        if (i < 0 or i >= len) return "";
        const t = c.file.table(dd.ids.cal_names) orelse return "";
        const row = at + @as(u32, @intCast(i));
        if (row >= t.rows) return "";
        return t.text(row, 0);
    }

    /// Month name `m` in form `form` (format long, short, narrow, then stand-alone).
    fn month(c: Cal, form: u32, m: usize) []const u8 {
        const len = c.get(dd.cal.months_len);
        return c.listName(c.get(dd.cal.months_at) + form * len, len, @intCast(m));
    }

    fn era(c: Cal, width: u32, e: i64) []const u8 {
        const len = c.get(dd.cal.eras_len);
        return c.listName(c.get(dd.cal.eras_at) + width * len, len, e);
    }

    fn yearName(c: Cal, cyc: i64) []const u8 {
        return c.listName(c.get(dd.cal.years_at), c.get(dd.cal.years_len), cyc - 1);
    }

    /// The calendar's own time pattern, when its times differ from the Gregorian locale's:
    /// by timeStyle, else by time key. `zone`: the pattern's z letters stand for the short name.
    pub fn time(c: Cal, f: [9]u8, fsd: u32, cy: u32, ts: ?u8, zone: bool) ?[]const u8 {
        if (c.get(dd.cal.has_time) == 0) return null;
        if (ts) |i| return c.pattern(dd.cal.time_styles + @as(u16, @intCast(cy * 4 + i)));
        const tk = ((((@as(u32, f[6]) * 3 + f[7]) * 3 + f[8]) * 7 + cy) * 4 + f[5]) * 4 + fsd;
        return c.cell(if (zone) dd.cal.timez else dd.cal.time, tk);
    }

    /// The pattern of this calendar: its own date part, glued to `time`, the locale's Gregorian
    /// pattern for the same options without date fields.
    pub fn compose(c: Cal, out: anytype, f: [9]u8, ds: ?u8, time_p: []const u8, zone: bool) void {
        if (ds) |d| {
            const dp = c.pattern(dd.cal.styles + d) orelse "";
            if (time_p.len == 0) return out.add(dp);
            return joinTo(out, c.text(dd.cal.style_glue + d), dp, time_p);
        }
        const dk = (((@as(u32, f[0]) * 4 + f[1]) * 3 + f[2]) * 6 + f[3]) * 3 + f[4];
        if (time_p.len == 0) return out.add(c.cell(if (zone) dd.cal.datez else dd.cal.date, dk) orelse "");
        if (dk == 0) return out.add(time_p);
        const only_era = f[1] != 0 and f[0] == 0 and f[2] == 0 and f[3] == 0 and f[4] == 0;
        const era_only = [_][]const u8{ "", "GGGG", "G", "GGGGG" };
        const d = if (only_era) era_only[f[1]] else c.cell(dd.cal.date, dk) orelse "";
        const g: u16 = if (f[3] == 3 and f[0] != 0) 0 else if (f[3] == 3) 1 else if (f[3] == 4) 2 else 3;
        joinTo(out, c.text(dd.cal.glue + g), d, time_p);
    }
};

fn joinTo(out: anytype, glue: []const u8, d: []const u8, t: []const u8) void {
    var i: u32 = 0;
    var date_done = false;
    var time_done = false;
    while (i < glue.len) {
        if (!date_done and std.mem.startsWith(u8, glue[i..], "{1}")) {
            out.add(d);
            date_done = true;
            i += 3;
        } else if (!time_done and std.mem.startsWith(u8, glue[i..], "{0}")) {
            out.add(t);
            time_done = true;
            i += 3;
        } else {
            out.add(glue[i .. i + 1]);
            i += 1;
        }
    }
    assert(i == glue.len);
}

/// The calendar `id` of a date locale's file (or English's), if it has its data.
pub fn localeFor(f: data.File, id: u8) ?Cal {
    const t = f.table(dd.ids.cal_info) orelse return null;
    var r: u32 = 0;
    while (r < t.rows) : (r += 1) if (t.cell(r, dd.cal.id) == id) return .{ .file = f, .info = t, .row = r };
    assert(t.columns == 535);
    return null;
}

/// A calendar date: era index, year in era, month code, day, and for lunisolar calendars the
/// related Gregorian year and 60-year cycle position.
pub const Date = struct { era: i64 = 0, year: i64 = 0, month: usize = 0, day: i64 = 0, ry: i64 = 0, cyc: i64 = 0, leap: bool = false };

const jd_epoch: i64 = 2_440_588;
const ja_eras = [_][3]i64{ .{ 1868, 9, 8 }, .{ 1912, 7, 30 }, .{ 1926, 12, 25 }, .{ 1989, 1, 8 }, .{ 2019, 5, 1 } };

fn ceilDiv(a: i64, b: i64) i64 {
    return -@divFloor(-a, b);
}

fn islamicTab(days: i64, epoch: i64) Date {
    const jd = days + jd_epoch;
    const year = @divFloor(30 * (jd - epoch) + 10646, 10631);
    const ystart = epoch + 354 * (year - 1) + @divFloor(3 + 11 * year, 30);
    const month = std.math.clamp(ceilDiv(2 * (jd - 29 - ystart), 59), 0, 11);
    const mstart = ystart + ceilDiv(59 * month, 2);
    return .{ .year = year, .month = @intCast(month), .day = jd - mstart + 1 };
}

fn persian(days: i64) Date {
    const dse = days + jd_epoch - 1_948_320;
    const year = 1 + @divFloor(33 * dse + 3, 12053);
    const doy = dse - (365 * (year - 1) + @divFloor(8 * year + 21, 33));
    const month = if (doy < 216) @divTrunc(doy, 31) else @divTrunc(doy - 6, 30);
    const day = doy - (if (month < 7) month * 31 else month * 30 + 6) + 1;
    return .{ .year = year, .month = @intCast(@max(month, 0)), .day = day };
}

fn indianStart(y: i64) i64 {
    return tz.daysFromCivil(y + 78, 3, if (tz.leap(y + 78)) 21 else 22);
}

fn indian(days: i64, gy: i64) Date {
    var year = gy - 78;
    var yday = days - indianStart(year);
    if (yday < 0) {
        year -= 1;
        yday = days - indianStart(year);
    }
    const l1: i64 = if (tz.leap(year + 78)) 31 else 30;
    var month: i64 = 0;
    var day: i64 = 0;
    if (yday < l1) {
        day = yday + 1;
    } else {
        const md = yday - l1;
        if (md < 155) {
            month = 1 + @divTrunc(md, 31);
            day = @mod(md, 31) + 1;
        } else {
            month = 6 + @divTrunc(md - 155, 30);
            day = @mod(md - 155, 30) + 1;
        }
    }
    return .{ .year = year, .month = @intCast(month), .day = day };
}

fn coptic(days: i64, epoch: i64, off: i64) Date {
    const x = days + jd_epoch - epoch;
    const c4 = @divFloor(x, 1461);
    const r4 = x - c4 * 1461;
    const year = 4 * c4 + @divTrunc(r4, 365) - @divTrunc(r4, 1460);
    const doy = if (r4 == 1460) 365 else @mod(r4, 365);
    return .{ .year = year + off, .month = @intCast(@divTrunc(doy, 30)), .day = @mod(doy, 30) + 1 };
}

const hour_parts: i64 = 1080;
const day_parts: i64 = 24 * hour_parts;

fn hleap(y: i64) bool {
    return @mod(12 * y + 17, 19) >= 12;
}

/// Days from the Hebrew epoch to 1 Tishri of year y, with ICU's postponements.
fn hstart(y: i64) i64 {
    const months = @divFloor(235 * y - 234, 19);
    const frac = months * (12 * hour_parts + 793) + 11 * hour_parts + 204;
    var day = months * 29 + @divFloor(frac, day_parts);
    const parts = @mod(frac, day_parts);
    const wd = @mod(day, 7);
    if (wd == 2 or wd == 4 or wd == 6) day += 1;
    if (wd == 1 and parts > 15 * hour_parts + 204 and !hleap(y)) {
        day += 2;
    } else if (wd == 0 and parts > 21 * hour_parts + 589 and hleap(y - 1)) day += 1;
    return day;
}

fn hebrew(days: i64) Date {
    const d = days + jd_epoch - 347_998;
    var y = @divFloor(19 * d, 6940) + 1;
    var guard: u32 = 0;
    while (hstart(y) > d and guard < 8) : (guard += 1) y -= 1;
    while (hstart(y + 1) <= d and guard < 16) : (guard += 1) y += 1;
    const ty = @mod(hstart(y + 1) - hstart(y), 10) - 3;
    const is_leap = hleap(y);
    const ml = [13]i64{ 30, if (ty == 2) 30 else 29, if (ty == 0) 29 else 30, 29, 30, if (is_leap) 30 else 0, 29, 30, 29, 30, 29, 30, 29 };
    var r = d - hstart(y);
    var m: usize = 0;
    while (m < 12 and r >= ml[m]) : (m += 1) r -= ml[m];
    return .{ .year = y, .month = if (m == 6 and is_leap) 13 else m, .day = r + 1, .leap = is_leap };
}

/// Walks the months of a year from its first day, a set bit of `mask` marking a 30-day month.
fn monthOf(start_r: i64, mask: u16, last: usize) struct { usize, i64 } {
    var r = start_r;
    var m: usize = 0;
    while (m < last) : (m += 1) {
        const len: i64 = if ((mask >> @intCast(m)) & 1 == 1) 30 else 29;
        if (r < len) break;
        r -= len;
    }
    return .{ m, r + 1 };
}

fn i32At(t: data.Table, r: u32, c: u16) i64 {
    const v = @as(u32, t.cell(r, c)) | @as(u32, t.cell(r, c + 1)) << 16;
    return @as(i32, @bitCast(v));
}

/// The last row of a year table whose first day (column `c`) is at or before `days`.
fn yearRow(t: data.Table, c: u16, days: i64) u32 {
    var lo: u32 = 0;
    var hi: u32 = t.rows;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (i32At(t, mid, c) <= days) lo = mid + 1 else hi = mid;
    }
    assert(lo <= t.rows);
    return if (lo == 0) 0 else lo - 1;
}

fn lunisolar(id: u16, days: i64) Date {
    const t = tz.file().table(id).?;
    const r = yearRow(t, 0, days);
    const mask = t.cell(r, 2);
    const lp: usize = t.cell(r, 3);
    const ry: i64 = @as(i16, @bitCast(t.cell(r, 4)));
    const mo = monthOf(days - i32At(t, r, 0), mask, 12);
    const m = mo[0];
    var month = m;
    var is_leap = false;
    if (lp != 0 and m == lp) {
        month = 11 + lp;
        is_leap = true;
    } else if (lp != 0 and m > lp) month = m - 1;
    const cyc = @mod(ry - 4, 60) + 1;
    return .{ .era = @divFloor(ry + 2636, 60) + 1, .year = cyc, .month = month, .day = mo[1], .ry = ry, .cyc = cyc, .leap = is_leap };
}

fn hijri(id: u16, days: i64) Date {
    const t = tz.file().table(id).?;
    assert(t.rows >= 1);
    if (days < i32At(t, 0, 1) or days >= i32At(t, t.rows - 1, 1) + 354) return islamicTab(days, 1_948_440);
    const r = yearRow(t, 1, days);
    const mo = monthOf(days - i32At(t, r, 1), t.cell(r, 3), 11);
    return .{ .year = @as(i16, @bitCast(t.cell(r, 0))), .month = mo[0], .day = mo[1] };
}

/// The calendar date of local day `days` (since 1970-01-01), whose Gregorian date is `g`.
pub fn fields(id: u8, days: i64, g: tz.Civil) Date {
    const y = g.y;
    const greg = Date{ .month = g.m - 1, .day = g.d };
    var out = greg;
    switch (id) {
        1 => out.year = y + 543,
        2 => if (y > 1911) {
            out.era = 1;
            out.year = y - 1911;
        } else {
            out.year = 1912 - y;
        },
        3 => {
            var e: usize = 0;
            for (ja_eras, 0..) |x, i| if (days >= tz.daysFromCivil(x[0], @intCast(x[1]), @intCast(x[2]))) {
                e = i;
            };
            out.era = @intCast(e);
            out.year = y - ja_eras[e][0] + 1;
        },
        4 => return persian(days),
        5 => return islamicTab(days, 1_948_440),
        6 => return islamicTab(days, 1_948_439),
        7 => return hijri(dd.ids.umalqura, days),
        8, 9 => return hijri(dd.ids.islamic, days),
        10 => return hebrew(days),
        11 => return indian(days, y),
        12 => return coptic(days, 1_824_665, 0),
        13 => return coptic(days, 1_723_856, 0),
        14 => return coptic(days, 1_723_856, 5500),
        15 => return lunisolar(dd.ids.chinese, days),
        16 => return lunisolar(dd.ids.dangi, days),
        else => if (y > 0) {
            out.era = 1;
            out.year = y;
        } else {
            out.year = 1 - y;
        },
    }
    assert(out.day >= 1);
    return out;
}

/// The numbering a pattern mark selects for the field after it, from the mark's UTF-8 bytes.
pub fn mark(p: []const u8) ?u8 {
    if (p.len < 3 or p[0] != 0xee or p[1] != 0x80) return null;
    if (p[2] < 0x81 or p[2] > 0x84) return null;
    return p[2] - 0x80;
}

const hani = [_][]const u8{ "〇", "一", "二", "三", "四", "五", "六", "七", "八", "九" };

/// ICU's %hebrew numbering for 1 to 999, with geresh and gershayim.
fn hebr(w: *Writer, n: i64) Writer.Error!void {
    const H = [_][]const u8{ "", "ק", "ר", "ש", "ת", "תק", "תר", "תש", "תת", "תתק" };
    const T = [_][]const u8{ "", "י", "כ", "ל", "מ", "נ", "ס", "ע", "פ", "צ" };
    const O = [_][]const u8{ "", "א", "ב", "ג", "ד", "ה", "ו", "ז", "ח", "ט" };
    const a: u32 = @intCast(@mod(n, 1000));
    const h = a / 100 % 10;
    const t = a / 10 % 10;
    const o = a % 10;
    var buf: [64]u8 = undefined;
    var s: Writer = .fixed(&buf);
    try s.writeAll(H[h]);
    if (t == 1 and (o == 5 or o == 6)) {
        try s.writeAll("ט");
        try s.writeAll(if (o == 5) "ו" else "ז");
    } else if (a % 100 == 44 and h == 7) {
        try s.writeAll("דמ");
    } else if (a % 100 == 98 and h == 6) {
        try s.writeAll("חצ");
    } else {
        try s.writeAll(T[t]);
        try s.writeAll(O[o]);
    }
    // Every letter is two bytes: a geresh follows one letter, gershayim precede the last.
    const text = s.buffered();
    if (text.len == 2) return w.print("{s}׳", .{text});
    if (text.len < 2) return w.writeAll(text);
    const last = text[text.len - 2 ..];
    try w.print("{s}״{s}", .{ text[0 .. text.len - 2], if (std.mem.eql(u8, last, "פ")) "ף" else last });
}

fn marked(w: *Writer, m: u8, v: i64, year: bool) Writer.Error!void {
    switch (m) {
        1 => try hebr(w, if (year and v > 5000 and v < 6000) v - 5000 else v),
        2 => {
            var buf: [24]u8 = undefined;
            const s = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable;
            for (s) |ch| if (std.ascii.isDigit(ch)) try w.writeAll(hani[ch - '0']) else try w.writeByte(ch);
        },
        3 => {
            const d: usize = @intCast(std.math.clamp(v, 0, 30));
            if (d >= 1 and d <= 9) try w.print("初{s}", .{hani[d]}) else if (d == 10) try w.writeAll("初十") else if (d >= 11 and d <= 19) try w.print("十{s}", .{hani[d - 10]}) else if (d == 20) try w.writeAll("二十") else if (d >= 21 and d <= 29) try w.print("廿{s}", .{hani[d - 20]}) else try w.writeAll("三十");
        },
        else => if (v == 1) try w.writeAll("元") else try w.print("{d}", .{v}),
    }
}

fn num(w: *Writer, v: i64, n: u32) Writer.Error!void {
    if (n >= 2) return w.print("{d:0>2}", .{@as(u64, @intCast(@mod(v, 100)))});
    try w.print("{d}", .{v});
}

/// Writes the part a calendar field letter formats to and returns its type, or returns null
/// for the letters calendars leave alone.
pub fn field(c: Cal, f: Date, letter: u8, n: u32, mk: ?u8, w: *Writer) Writer.Error!?[]const u8 {
    const width: u32 = if (n == 4) 0 else if (n == 5) 2 else 1;
    const id = c.id();
    const luni = id == 15 or id == 16;
    switch (letter) {
        'G' => {
            if (luni) try w.print("{d}", .{f.era}) else try w.writeAll(c.era(width, f.era));
            return "era";
        },
        'y' => {
            if (mk) |m| try marked(w, m, f.year, true) else try num(w, f.year, n);
            return "year";
        },
        'r' => {
            try w.print("{d}", .{f.ry});
            return "relatedYear";
        },
        'U' => {
            try w.writeAll(c.yearName(f.cyc));
            return "yearName";
        },
        'M', 'L' => {
            if (n > 2) {
                try w.writeAll(c.month(@as(u32, @intFromBool(letter == 'L')) * 3 + width, f.month));
                return "month";
            }
            const mn: usize = if (id == 10 and f.leap) (if (f.month == 13) 7 else f.month + 1) else if (id == 10) (if (f.month <= 5) f.month + 1 else f.month) else if (luni and f.month >= 12) f.month - 11 else f.month + 1;
            if (luni and f.month >= 12) {
                var buf: [8]u8 = undefined;
                var nw: Writer = .fixed(&buf);
                try num(&nw, @intCast(mn), n);
                const leap = c.text(dd.cal.leap);
                if (std.mem.indexOf(u8, leap, "{0}")) |at| {
                    try w.writeAll(leap[0..at]);
                    try w.writeAll(nw.buffered());
                    try w.writeAll(leap[at + 3 ..]);
                } else try w.writeAll(leap);
            } else try num(w, @intCast(mn), n);
            return "month";
        },
        'd' => {
            if (mk) |m| try marked(w, m, f.day, false) else try num(w, f.day, n);
            return "day";
        },
        else => return null,
    }
}
